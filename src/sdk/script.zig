//! A shell or Python pass reconstructs its local frames up to the next unanswered call.
//! The journal supplies every prior file observation, including failed writes. A pass owns
//! no interpreter heap between waits and never calls a host handler under the volume lock.
//! `Live` runs an `exec` script instead, which keeps its frames in place at a wait, since no
//! checkpoint can hold it.
const std = @import("std");
const volume = @import("files");
const shell = @import("shell");
const python = @import("python.zig");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Digest = volume.storage.Digest;
const Writer = std.Io.Writer;
/// The most commands one script leaves to the host.
pub const max_host_commands = 64;
/// The deepest level of the runtime's call tree, `max_depth` in src/abi/contract.zon.
const max_depth = 16;
const has_shell = !@hasDecl(shell, "unavailable");
const PythonRun = if (python.available) *python.Running else void;

pub const Language = enum { sh, py };
pub const Request = struct {
    source: Bytes,
    stdin: Bytes = "",
    argv: []const Bytes = &.{},
    /// Runs as `sh.exec` and `py.exec` do: an unknown command fails as in bash and an unknown
    /// tool raises, so the only calls are the runtime's own tools and the loads a lazy file
    /// waits on. Null leaves the field out of a spawned run's saved request.
    exec: ?bool = null,
    /// Commands a spawned shell script leaves to the host, though the runtime provides them.
    /// Null leaves the field out of the saved request.
    host_commands: ?[]const Bytes = null,
};
pub const Reply = struct { value: Bytes, failed: bool = false };
/// A finished `exec` run's status and streams, which its caller reads without parsing JSON.
pub const Streams = struct { status: u8, stdout: Bytes, stderr: Bytes };
const Command = struct { status: u8, stderr: Bytes = "", stdout: Bytes = "" };
pub const Error = error{ OutOfMemory, Limit, InvalidJson, Unsupported, Diverged, Closed, Storage };

pub const Kind = enum {
    command,
    /// A tool's JSON input and result, whichever language calls it.
    value,
    file,
    /// A wait on an unloaded file of a lazy mount, keyed by the file operation's digest.
    load,

    /// Include the reply format so a shell command cannot replay as a Python tool.
    pub fn key(kind: Kind, name: Bytes, input: Bytes) Digest {
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update(@tagName(kind));
        hash.update(name);
        hash.update(&.{0});
        hash.update(input);
        return hash.finalResult();
    }

    /// Reject a malformed resolution before the caller consumes any pending call.
    pub fn validate(kind: Kind, gpa: Allocator, value: Bytes) Error!void {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const parse = std.json.parseFromSliceLeaky;
        switch (kind) {
            .value => if (!try std.json.validate(arena, value)) return error.InvalidJson,
            .command => _ = parse(Command, arena, value, .{}) catch return error.InvalidJson,
            .load => if (!std.mem.eql(u8, value, "null")) return error.InvalidJson,
            .file => unreachable,
        }
    }
};

/// A script keeps its observations across passes, even after the host takes the cell's answers.
pub const Journal = struct {
    remaining: u32,
    entries: std.ArrayList(Effect) = .empty,

    pub const Effect = struct { key: Digest, reply: Reply };

    /// The checkpoint and the next pass borrow this prefix until the next append.
    pub fn history(j: *const Journal) []const Effect {
        return j.entries.items;
    }

    /// Copy both live and restored observations into the script's arena.
    pub fn append(j: *Journal, arena: Allocator, effect: Effect) Error!void {
        // Charge the digest, flag and wire length, independent of native pointer size.
        const cost = @sizeOf(Digest) + 1 + 4 + effect.reply.value.len;
        if (cost > j.remaining) return error.Limit;
        var owned = effect;
        owned.reply.value = try arena.dupe(u8, effect.reply.value);
        try j.entries.append(arena, owned);
        j.remaining -= @intCast(cost);
    }
};

/// Steps of every shell process in one slice, about 4 ms of `while :; do :; done`.
pub const shell_steps: u64 = 1 << 16;

pub const Pass = struct {
    gpa: Allocator,
    arena: Allocator,
    tree: ?*volume.Volume,
    access: volume.Access,
    fuel: u64,
    memory: u32,
    /// The run's level in the runtime's call tree. A `python -c` in the shell runs one level
    /// below it, and no run goes past `max_depth`.
    depth: u8 = 0,
    /// The fuel the run had left when it ended or stopped, which its lender takes back.
    left: u64 = 0,
    /// The view's variables, which the shell exports.
    env: []const shell.Entry = &.{},
    /// The same variables as `NAME=VALUE` strings, which Python reads from `os.environ`.
    environ: []const []const u8 = &.{},
    py: bool,
    unread: []const Journal.Effect,
    context: *anyopaque,
    /// Starts a call. An empty input is one the script left out, which reads as `null`.
    issue: *const fn (*anyopaque, Kind, Bytes, Bytes) Error!?Reply,
    record: *const fn (*anyopaque, Reply) Error!void,
    /// Whether the runtime answers a tool of this name itself.
    registered: *const fn (*anyopaque, Bytes) bool,
    /// True once a close, a revocation or a cancellation must end the pass. The pass asks
    /// after each slice of the shell or Python and then fails with `error.Closed`.
    interrupted: *const fn (*anyopaque) bool,
    // The volume's `after` hook borrows the quoted digest from `before`.
    file_input: [2 + 2 * @sizeOf(Digest)]u8 = undefined,
    stopped: bool = false,
    failure: ?Error = null,
    /// Set from the request, as `Request.exec` describes.
    exec: bool = false,
    /// Set from the request, as `Request.host_commands` describes.
    host_commands: []const Bytes = &.{},
    /// An `exec` run's result once it ends, in the arena.
    streams: ?Streams = null,
    /// The root script of a cell, which `py.spawn` starts. Outside `exec`, its imports of
    /// modules the machine lacks yield the whole script as `py.command`.
    spawned: bool = false,
    /// The clocks and entropy Python reads, and the time its writes stamp. A journaled pass
    /// has none, so it repeats alike.
    clock: if (python.available) ?python.Host else void = if (python.available) null else {},
    time: i64 = 0,
    /// Set by `Live`: a call keeps the script's frames, and the command or tool that made it
    /// runs again once `answer` holds the reply.
    live: bool = false,
    /// True once the shell or Python must return to `Live` with its frames kept.
    waiting: bool = false,
    /// A call left through `issue` and has no reply yet.
    asked: bool = false,
    answer: ?Reply = null,
    /// The live shell runs a command inside a tool that keeps no frames, so no call can wait.
    held: bool = false,
    /// A `python3` the live shell runs, kept across its waits and slices.
    nested: ?Nested = null,

    const Nested = struct { running: PythonRun, lent: u64 };

    pub fn run(p: *Pass, language: Language, input: Request) Error!?Bytes {
        if (input.argv.len > python.max_argv) return error.Unsupported;
        assert(!p.live);
        p.exec = input.exec orelse false;
        p.host_commands = input.host_commands orelse &.{};
        if (p.host_commands.len > max_host_commands) return error.Unsupported;
        if (p.tree) |tree| {
            assert(tree.private);
            assert(tree.trace == null);
            tree.trace = .{ .context = p, .before = before, .after = after };
        }
        defer if (p.tree) |tree| {
            tree.trace = null;
        };
        return switch (language) {
            .sh => if (comptime !has_shell) error.Unsupported else blk: {
                var argv: [python.max_argv + 2]Bytes = undefined;
                argv[0] = "-c";
                argv[1] = input.source;
                @memcpy(argv[2..][0..input.argv.len], input.argv);
                const running = try shell.Running.create(p.gpa, .{
                    .argv = argv[0 .. input.argv.len + 2],
                    .stdin = input.stdin,
                    .env = p.env,
                    .tree = p.tree,
                    .access = p.access,
                    .hidden = p.host_commands,
                    .fuel = p.fuel,
                    .memory = p.memory,
                    .host = .{ .context = p, .command = command, .stopped = &p.stopped },
                });
                defer running.destroy();
                while (!running.advance(shell_steps)) {
                    if (!p.interrupted(p.context)) continue;
                    p.left = running.fuelLeft();
                    return error.Closed;
                }
                var result = try running.finish();
                defer result.deinit();
                p.left = result.fuel_left;
                if (result.limited) p.stop(error.Limit);
                break :blk p.finish(result.exit_code, result.stdout, result.stderr);
            },
            .py => if (comptime python.available) p.runScript(input) else error.Unsupported,
        };
    }

    // Only the prefix from the start of this pass can replay. New observations belong
    // to the next pass, so a fresh write cannot become the answer to the next read.
    fn request(p: *Pass, kind: Kind, name: Bytes, input: Bytes) Error!?Reply {
        if (p.live) {
            if (p.held) return .{ .failed = true, .value = "\"cannot wait inside another command\"" };
            if (p.answer) |reply| {
                p.answer = null;
                return reply;
            }
            assert(!p.asked);
            const early = try p.issue(p.context, kind, name, input);
            assert(early == null);
            p.asked = true;
            p.waiting = true;
            return null;
        }
        // The loads an operation waited on precede its observation, and the operation now
        // runs past them.
        if (kind == .file) {
            const load = Kind.load.key("fs.load", input);
            while (p.unread.len != 0 and std.mem.eql(u8, &p.unread[0].key, &load)) p.unread = p.unread[1..];
        }
        if (p.unread.len == 0) return p.issue(p.context, kind, name, input);
        const effect = p.unread[0];
        const text = if (input.len == 0) "null" else input;
        if (!std.mem.eql(u8, &kind.key(name, text), &effect.key)) return error.Diverged;
        p.unread = p.unread[1..];
        return effect.reply;
    }

    fn finish(p: *Pass, status: u8, stdout: Bytes, stderr: Bytes) Error!?Bytes {
        if (p.failure) |err| return err;
        if (p.unread.len != 0) return error.Diverged;
        if (p.stopped) return null;
        if (p.exec) p.streams = .{
            .status = status,
            .stdout = try p.arena.dupe(u8, stdout),
            .stderr = try p.arena.dupe(u8, stderr),
        };
        return try std.json.Stringify.valueAlloc(p.arena, .{
            .exitCode = status,
            .stderr = stderr,
            .stdout = stdout,
        }, .{});
    }

    // Ends the pass at a call with no reply yet. A live script waits in place instead.
    fn pend(p: *Pass) void {
        if (p.live) assert(p.waiting) else p.stop(null);
    }

    fn stop(p: *Pass, err: ?Error) void {
        if (!p.stopped) p.failure = err;
        p.stopped = true;
    }

    fn runScript(p: *Pass, input: Request) Error!?Bytes {
        const running = try python.Running.create(p.gpa, p.invocation(input, p.access.cwd));
        defer running.destroy();
        if (p.spawned and !p.exec) {
            if (try p.escalate(running, input)) |reply|
                return p.finish(reply.status, reply.stdout, reply.stderr);
            // The call waits for its reply, which the next pass replays.
            if (p.stopped) return p.finish(0, "", "");
        }
        while (!running.advance()) {
            if (!p.interrupted(p.context)) continue;
            p.left = running.fuelLeft();
            return error.Closed;
        }
        // An ended run answers `advance` with true and runs nothing.
        assert(running.advance());
        p.left = running.fuelLeft();
        var result = try running.finish();
        defer result.deinit();
        return p.finish(result.exit_code, result.stdout, result.stderr);
    }

    // Yields the whole script as `py.command` when an import names a module the machine
    // cannot import, before any guest code runs. Returns the reply, or null to run the
    // script here, as after a declined call, which then raises ModuleNotFoundError.
    fn escalate(p: *Pass, running: *python.Running, input: Request) Error!?Command {
        assert(p.spawned);
        assert(!p.stopped);
        // No request precedes the scan, so the whole history is unread.
        const first = p.unread.len == 0;
        // The lookups read the volume outside the journal, so the pass records the same
        // observations as before the scan existed.
        const trace = if (p.tree) |tree| tree.trace else null;
        if (p.tree) |tree| tree.trace = null;
        const scanned = running.missing(p.arena, input.source);
        if (p.tree) |tree| tree.trace = trace;
        const modules = try scanned orelse return null;
        if (modules.len == 0) return null;
        const data = try std.json.Stringify.valueAlloc(p.arena, .{
            .source = input.source,
            .argv = input.argv,
            .stdin = input.stdin,
            .cwd = p.access.cwd,
            .modules = modules,
        }, .{});
        // Only a cell's first pass yields. A later pass replays the call only when it opens
        // the journal, so a wait saved before the scan existed resumes without it.
        const key = Kind.command.key("py.command", data);
        if (!first and !std.mem.eql(u8, &p.unread[0].key, &key)) return null;
        const reply = try p.request(.command, "py.command", data) orelse {
            p.stop(null);
            return null;
        };
        if (reply.failed) return null;
        return std.json.parseFromSliceLeaky(Command, p.arena, reply.value, .{}) catch
            error.InvalidJson;
    }

    // A `python -c` the shell runs is one level below it. It borrows at most half the
    // calling process's fuel and pays what it spends, and its heap comes from the process's
    // own budget, at most half of it, so the command stays within the script's bounds. Null
    // when a live run waits or its slice ended: the shell runs the command again to go on.
    fn runPython(p: *Pass, call: shell.Call) Error!?python.Execution {
        const nested = p.nested orelse try p.startPython(call);
        const keeps = p.live and !p.held;
        p.nested = if (keeps) nested else null;
        // A live run ends here on every path but its waits.
        const running = nested.running;
        const ended = while (!running.advance()) {
            if (keeps) {
                p.waiting = true;
                return null;
            }
            if (p.interrupted(p.context)) break false;
        } else true;
        p.nested = null;
        defer running.destroy();
        const left = running.fuelLeft();
        assert(left <= nested.lent);
        call.fuel.* -= nested.lent - left;
        // The shell's next slice ends the pass, as `run` does.
        if (!ended) return error.Closed;
        return try running.finish();
    }

    fn startPython(p: *Pass, call: shell.Call) Error!Nested {
        var nested = try p.pythonInvocation(call);
        if (nested.argv.len > python.max_argv) return error.Unsupported;
        if (p.depth >= max_depth) return error.Limit;
        const lent = call.fuel.* / 2;
        if (lent == 0) return error.Limit;
        nested.fuel = lent;
        nested.depth = p.depth + 1;
        // The budget refuses a heap past what the process has free, so the heap halves
        // until it fits or falls below the interpreter's least.
        // A u32 halves to zero within 32 tries, and the interpreter refuses before then.
        const running = for (0..32) |halvings| {
            nested.memory = call.memory >> @intCast(halvings);
            break python.Running.create(call.gpa, nested) catch |err| switch (err) {
                error.OutOfMemory => continue,
                error.Limit => return error.Limit,
            };
        } else return error.Limit;
        return .{ .running = running, .lent = lent };
    }

    // The run a `python3` command names, as CPython's command line reads it: `-c SOURCE`,
    // `-m MODULE`, `-` or no argument for a script on stdin, or a script's path, each with
    // the arguments after it.
    fn pythonInvocation(p: *Pass, call: shell.Call) Error!python.Invocation {
        const argv = call.argv;
        assert(shell.pythonCommand(argv));
        const flag: Bytes = if (argv.len > 1) argv[1] else "-";
        const rest = argv[@min(argv.len, 2)..];
        var nested = p.invocation(.{ .source = "", .stdin = call.stdin }, call.cwd);
        nested.program = argv[0];
        if (std.mem.eql(u8, flag, "-c")) {
            nested.source = argv[2];
            nested.argv = argv[3..];
        } else if (std.mem.eql(u8, flag, "-m")) {
            // `runpy` finds the module, sets `sys.argv[0]` and runs it as `__main__`, as
            // CPython's `-m` does. A JSON string is a Python string literal.
            nested.source = try p.arena.print("import runpy\nrunpy._run_module_as_main({f})\n", .{
                std.json.fmt(argv[2], .{}),
            });
            nested.argv = argv[3..];
            nested.argv0 = "-m";
        } else if (std.mem.eql(u8, flag, "-")) {
            nested.source = call.stdin;
            nested.stdin = "";
            nested.argv = rest;
            nested.argv0 = "-";
            nested.filename = "<stdin>";
        } else {
            const path = try std.fs.path.resolveAllocPosix(p.arena, &.{ call.cwd, flag });
            nested.argv = rest;
            nested.argv0 = flag;
            nested.script = path;
            nested.filename = path;
        }
        assert(nested.argv.len < argv.len);
        return nested;
    }

    fn invocation(p: *Pass, input: Request, cwd: Bytes) python.Invocation {
        assert(input.argv.len <= python.max_argv);
        var access = p.access;
        access.cwd = cwd;
        assert(access.cwd.len == cwd.len);
        return .{
            .source = input.source,
            .stdin = input.stdin,
            .argv = input.argv,
            .env = p.environ,
            .tree = p.tree,
            .access = access,
            .fuel = p.fuel,
            .memory = p.memory,
            .depth = p.depth,
            .time = p.time,
            .host = p.clock,
            .tools = .{ .context = p, .call = tool, .waiting = if (p.live) &p.waiting else null },
        };
    }

    // Python passes JSON, or nothing for a call without an argument. It reads the JSON result
    // or, with `failed` set, the message. Null ends the pass, or keeps a live run waiting.
    fn tool(ctx: *anyopaque, name: Bytes, input: Bytes, failed: *bool) ?Bytes {
        const p: *Pass = @ptrCast(@alignCast(ctx));
        if (p.stopped) return null;
        const known = p.registered(p.context, name);
        // A script cannot start another one or read files through `tools`. Only a spawned
        // run's host can answer a name the runtime does not know.
        if (!known and (p.exec or own(name))) {
            failed.* = true;
            return p.arena.print("Unknown tool: {s}", .{name}) catch {
                p.stop(error.OutOfMemory);
                return null;
            };
        }
        const answer = p.request(.value, name, input) catch |err| {
            p.stop(err);
            return null;
        } orelse {
            p.pend();
            return null;
        };
        failed.* = answer.failed;
        if (!answer.failed) return answer.value;
        return std.json.parseFromSliceLeaky(Bytes, p.arena, answer.value, .{}) catch {
            p.stop(error.InvalidJson);
            return null;
        };
    }

    // The capabilities a script reaches as its own files, commands and interpreter.
    fn own(name: Bytes) bool {
        const dot = std.mem.findScalar(u8, name, '.') orelse return false;
        for ([_]Bytes{ "fs", "js", "py", "sh" }) |tool_name| {
            if (std.mem.eql(u8, name[0..dot], tool_name)) return true;
        }
        return false;
    }

    fn command(ctx: ?*anyopaque, call: shell.Call, out: *Writer, err: *Writer) ?u8 {
        const p: *Pass = @ptrCast(@alignCast(ctx.?));
        if (p.stopped) return 0;
        p.held = p.live and !call.waits;
        defer p.held = false;
        return p.execute(call, out, err) catch |failure| {
            p.stop(if (failure == error.WriteFailed) error.Limit else @errorCast(failure));
            return 0;
        };
    }

    // Null when nothing answers the command, which the shell reports as bash does.
    fn execute(p: *Pass, call: shell.Call, out: *Writer, err: *Writer) (Error || Writer.Error)!?u8 {
        const argv = call.argv;
        const name = argv[0];
        if (p.leaves(name)) return try p.ask(call, out, err);
        if (comptime python.available) {
            // `shell.inspect` reports these commands as utilities by the same function.
            if (p.py and shell.pythonCommand(argv)) {
                var result = try p.runPython(call) orelse return 0;
                defer result.deinit();
                try err.writeAll(result.stderr);
                try out.writeAll(result.stdout);
                return result.exit_code;
            }
        }
        if (p.registered(p.context, name)) return try p.callTool(call, out, err);
        if (std.mem.eql(u8, name, "curl") and p.registered(p.context, "net.fetch")) {
            switch (shell.curlCommand(argv)) {
                .fetch => |curl| return try p.fetch(call, curl, out, err),
                // A spawned run's host may have the whole program.
                .unsupported => |option| if (p.exec) {
                    try err.print("curl: option {s}: not supported here\n", .{option});
                    return 2;
                },
            }
        }
        if (p.exec) return null;
        return try p.ask(call, out, err);
    }

    // Whether the request leaves the command `name` to the host.
    fn leaves(p: *const Pass, name: Bytes) bool {
        assert(p.host_commands.len <= max_host_commands);
        assert(p.host_commands.len == 0 or !p.exec);
        for (p.host_commands) |left| if (std.mem.eql(u8, left, name)) return true;
        return false;
    }

    // Sends the command to the host as `sh.command`, which answers its status and streams.
    fn ask(p: *Pass, call: shell.Call, out: *Writer, err: *Writer) (Error || Writer.Error)!u8 {
        assert(!p.exec);
        const argv = call.argv;
        assert(argv.len > 0);
        var data = Writer.Allocating.init(p.arena);
        const w = &data.writer;
        try w.print("{{\"argv\":{f},\"cwd\":{f},\"stdin\":{f},\"env\":{{", .{
            std.json.fmt(argv, .{}), std.json.fmt(call.cwd, .{}), std.json.fmt(call.stdin, .{}),
        });
        for (call.env, 0..) |entry, i| {
            if (i != 0) try w.writeByte(',');
            try w.print("{f}:{f}", .{ std.json.fmt(entry.name, .{}), std.json.fmt(entry.value, .{}) });
        }
        try w.writeAll("}}");
        const reply = try p.request(.command, "sh.command", data.written()) orelse {
            p.pend();
            return 0;
        };
        if (reply.failed) {
            const message = std.json.parseFromSliceLeaky(Bytes, p.arena, reply.value, .{}) catch
                return error.InvalidJson;
            try err.print("{s}\n", .{message});
            return 127;
        }
        const result = std.json.parseFromSliceLeaky(Command, p.arena, reply.value, .{}) catch
            return error.InvalidJson;
        try err.writeAll(result.stderr);
        try out.writeAll(result.stdout);
        return result.status;
    }

    // A tool named as a command takes the input JavaScript gives it: its one argument read as
    // JSON or, when it is not JSON, as text. Text prints as it is, another result as JSON,
    // and `null` prints nothing. A failure prints its message and ends with status 1.
    fn callTool(p: *Pass, call: shell.Call, out: *Writer, err: *Writer) (Error || Writer.Error)!u8 {
        const argv = call.argv;
        assert(argv.len > 0);
        // A loop that reads its lines from standard input keeps them.
        call.unread.* = true;
        if (argv.len > 2) {
            try err.print("{s}: takes one argument, as JSON or text\n", .{argv[0]});
            return 2;
        }
        const input = if (argv.len == 1) "" else if (try std.json.validate(p.arena, argv[1]))
            argv[1]
        else
            try std.json.Stringify.valueAlloc(p.arena, argv[1], .{});
        const reply = try p.request(.value, argv[0], input) orelse {
            p.pend();
            return 0;
        };
        if (reply.failed) {
            const message = std.json.parseFromSliceLeaky(Bytes, p.arena, reply.value, .{}) catch
                return error.InvalidJson;
            try err.print("{s}: {s}\n", .{ argv[0], message });
            return 1;
        }
        const value = std.mem.trim(u8, reply.value, " \t\r\n");
        if (std.mem.eql(u8, value, "null")) return 0;
        const text = if (value[0] != '"') value else std.json.parseFromSliceLeaky(Bytes, p.arena, value, .{}) catch
            return error.InvalidJson;
        try out.writeAll(text);
        if (!std.mem.endsWith(u8, text, "\n")) try out.writeByte('\n');
        return 0;
    }

    // `curl` sends its GET through `net.fetch`, so the view's hosts and redirect checks hold.
    fn fetch(
        p: *Pass,
        call: shell.Call,
        curl: shell.Curl,
        out: *Writer,
        err: *Writer,
    ) (Error || Writer.Error)!u8 {
        call.unread.* = true;
        const input = try std.json.Stringify.valueAlloc(p.arena, .{ .url = curl.url }, .{});
        const reply = try p.request(.value, "net.fetch", input) orelse {
            p.pend();
            return 0;
        };
        const parse = std.json.parseFromSliceLeaky;
        const shown = !curl.silent or curl.show_error;
        if (reply.failed) {
            const message = parse(Bytes, p.arena, reply.value, .{}) catch return error.InvalidJson;
            if (shown) try err.print("curl: (7) Failed to fetch {s}: {s}\n", .{ curl.url, message });
            return 7;
        }
        const Response = struct { body: Bytes, status: u16 };
        const response = parse(Response, p.arena, reply.value, .{}) catch return error.InvalidJson;
        if (curl.fail and response.status >= 400) {
            if (shown) try err.print("curl: (22) The requested URL returned error: {d}\n", .{response.status});
            return 22;
        }
        const path = curl.output orelse {
            try out.writeAll(response.body);
            return 0;
        };
        if (std.mem.eql(u8, path, "/dev/null")) return 0;
        const tree = p.tree orelse return unwritable(path, shown, err);
        var access = p.access;
        access.cwd = call.cwd;
        _ = tree.apply(access, .{ .op = .upsert, .path = path, .a = response.body, .time = p.time }) catch |failure| {
            if (failure == error.OutOfMemory) return error.OutOfMemory;
            return unwritable(path, shown, err);
        };
        return 0;
    }

    fn unwritable(path: Bytes, shown: bool, err: *Writer) Writer.Error!u8 {
        assert(path.len > 0);
        if (shown) try err.print("curl: (23) Failure writing output to {s}\n", .{path});
        return 23;
    }

    // The request digest covers binary payloads and the current directory. Absolute host
    // times and the allocator for the result do not participate in command identity.
    fn before(ctx: *anyopaque, access: volume.Access, r: volume.Request) volume.Error!?volume.Reply {
        const p: *Pass = @ptrCast(@alignCast(ctx));
        if (p.stopped) return error.Busy;
        const bytes = std.json.Stringify.valueAlloc(p.arena, .{
            access, r.op, r.path, r.a, r.b, r.revision, r.start, r.end, r.whole, r.atime, r.mtime,
        }, .{}) catch {
            p.stop(error.OutOfMemory);
            return error.OutOfMemory;
        };
        const digest = std.fmt.bytesToHex(volume.storage.digest(bytes), .lower);
        p.file_input = ("\"" ++ digest ++ "\"").*;
        const answer = p.request(.file, "script.fs", &p.file_input) catch |failure| {
            p.stop(failure);
            return error.Busy;
        } orelse return null;
        if (answer.failed) {
            inline for (@typeInfo(volume.Error).error_set.error_names.?) |name| {
                if (std.mem.eql(u8, answer.value, "\"" ++ name ++ "\""))
                    return @field(volume.Error, name);
            }
            p.stop(error.Diverged);
            return error.Busy;
        }
        return p.observed(answer.value) catch {
            p.stop(error.Diverged);
            return error.Busy;
        };
    }

    // A reply whose bytes are no text, such as a Git object, and those bytes in base64. JSON
    // spells them as a list of numbers otherwise, which takes three times the journal.
    const Binary = struct { Bytes, volume.Reply };

    fn observation(p: *Pass, reply: volume.Reply) Allocator.Error!Bytes {
        const options: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
        if (std.unicode.utf8ValidateSlice(reply.data))
            return std.json.Stringify.valueAlloc(p.arena, reply, options);
        const encoder = std.base64.standard.Encoder;
        const text = try p.arena.alloc(u8, encoder.calcSize(reply.data.len));
        var rest = reply;
        rest.data = "";
        const binary: Binary = .{ encoder.encode(text, reply.data), rest };
        return std.json.Stringify.valueAlloc(p.arena, binary, options);
    }

    // A checkpoint can hold either form, and an older one spells bytes as numbers.
    fn observed(p: *Pass, value: Bytes) !volume.Reply {
        const parse = std.json.parseFromSliceLeaky;
        if (value.len == 0 or value[0] != '[') return parse(volume.Reply, p.arena, value, .{});
        const text, var reply = try parse(Binary, p.arena, value, .{});
        const decoder = std.base64.standard.Decoder;
        const bytes = try p.arena.alloc(u8, try decoder.calcSizeForSlice(text));
        try decoder.decode(bytes, text);
        reply.data = bytes;
        return reply;
    }

    fn after(ctx: *anyopaque, result: volume.Error!volume.Reply) volume.Error!void {
        const p: *Pass = @ptrCast(@alignCast(ctx));
        // An offline mount cannot become a recorded missing file or a successful fallback.
        if (result) |_| {} else |err| switch (err) {
            error.Storage => return p.stop(error.Storage),
            // An unloaded file of a lazy mount waits on a load, as a JavaScript read does. The
            // pass stops before the observation, and the next pass repeats the operation.
            error.Pending => {
                const early = p.request(.load, "fs.load", &p.file_input) catch |failure|
                    return p.stop(failure);
                return p.stop(if (early == null) null else error.Diverged);
            },
            error.OutOfMemory => return p.stop(error.OutOfMemory),
            else => {},
        }
        const value = if (result) |reply|
            p.observation(reply)
        else |err|
            std.json.Stringify.valueAlloc(p.arena, @errorName(err), .{});
        const json = value catch {
            p.stop(error.OutOfMemory);
            return error.OutOfMemory;
        };
        p.record(p.context, .{ .value = json, .failed = if (result) |_| false else |_| true }) catch |err| {
            p.stop(err);
            return error.Busy;
        };
    }
};

/// An `exec` script that keeps its frames at a wait. No checkpoint holds it, so it needs no
/// journal: each step runs one slice, and a reply lets the call that asked for it go on.
pub const Live = struct {
    pass: Pass,
    run: union(Language) {
        sh: *shell.Running,
        py: PythonRun,
    },
    /// Holds one round: the request of the last call, its reply and what reading both takes.
    round: std.heap.ArenaAllocator,

    pub const Step = enum { ended, sliced, waiting };

    /// Starts a script with no slice run. `pass` keeps its variables until `destroy`, and its
    /// `arena` is the run's own.
    pub fn create(gpa: Allocator, language: Language, input: Request, pass: Pass) Error!*Live {
        if (input.argv.len > python.max_argv) return error.Unsupported;
        const l = try gpa.create(Live);
        errdefer gpa.destroy(l);
        l.* = .{ .pass = pass, .run = undefined, .round = .init(gpa) };
        errdefer l.round.deinit();
        const p = &l.pass;
        p.arena = l.round.allocator();
        p.live = true;
        p.exec = true;
        assert(p.unread.len == 0);
        assert(input.host_commands == null);
        switch (language) {
            .sh => if (comptime !has_shell) return error.Unsupported else {
                assert(input.argv.len == 0);
                l.run = .{ .sh = try shell.Running.create(gpa, .{
                    .argv = &.{ "-c", input.source },
                    .stdin = input.stdin,
                    .env = p.env,
                    .tree = p.tree,
                    .access = p.access,
                    .fuel = p.fuel,
                    .memory = p.memory,
                    .host = .{
                        .context = p,
                        .command = Pass.command,
                        .stopped = &p.stopped,
                        .waiting = &p.waiting,
                    },
                }) };
            },
            .py => if (comptime !python.available) return error.Unsupported else {
                l.run = .{ .py = try python.Running.create(gpa, p.invocation(input, p.access.cwd)) };
            },
        }
        return l;
    }

    /// Runs one slice. After `waiting`, `reply` must come before the next step.
    pub fn step(l: *Live) Error!Step {
        const p = &l.pass;
        assert(!p.asked);
        p.waiting = false;
        const ended = switch (l.run) {
            .sh => |running| if (comptime !has_shell) unreachable else running.advance(shell_steps),
            .py => |running| if (comptime !python.available) unreachable else running.advance(),
        };
        if (p.failure) |err| return err;
        if (ended) return .ended;
        return if (p.asked) .waiting else .sliced;
    }

    /// Answers the call the script waits on.
    pub fn reply(l: *Live, answer: Reply) Error!void {
        const p = &l.pass;
        assert(p.asked);
        assert(p.answer == null);
        // The call that asked reads its arguments again, so the last round can go.
        _ = l.round.reset(.retain_capacity);
        p.answer = .{ .value = try p.arena.dupe(u8, answer.value), .failed = answer.failed };
        p.asked = false;
    }

    /// The execution of an ended script, which the caller owns.
    pub fn finish(l: *Live) Error!python.Execution {
        const execution = switch (l.run) {
            .sh => |running| if (comptime !has_shell) unreachable else sh: {
                var ran = try running.finish();
                // As a Python run that spends its fuel, a script that met a bound fails.
                if (ran.limited) {
                    ran.deinit();
                    return error.Limit;
                }
                // The result takes the run's storage, which the owner's allocator holds and
                // both free raw, so a large output costs no second copy.
                assert(ran.storage.allocator.ptr == l.pass.gpa.ptr);
                break :sh python.Execution{
                    .exit_code = ran.exit_code,
                    .stdout = ran.stdout,
                    .stderr = ran.stderr,
                    .bytes = ran.storage.bytes,
                    .allocator = ran.storage.allocator,
                };
            },
            .py => |running| if (comptime !python.available) unreachable else try running.finish(),
        };
        assert(execution.stdout.len <= execution.bytes.len);
        return execution;
    }

    /// The fuel the script has left, ended or not.
    pub fn fuelLeft(l: *const Live) u64 {
        const left = switch (l.run) {
            .sh => |running| if (comptime !has_shell) unreachable else running.fuelLeft(),
            .py => |running| if (comptime !python.available) unreachable else running.fuelLeft(),
        };
        // The shell pays for a `python3` when it ends, so a stopped one still owes its part.
        const nested = l.pass.nested orelse return left;
        const spent = if (comptime python.available) nested.lent - nested.running.fuelLeft() else unreachable;
        assert(spent <= left);
        return left - spent;
    }

    pub fn destroy(l: *Live) void {
        // The nested run's heap comes from the shell's budget, so it goes first.
        if (l.pass.nested) |nested| if (comptime python.available) nested.running.destroy();
        switch (l.run) {
            .sh => |running| if (comptime has_shell) running.destroy(),
            .py => |running| if (comptime python.available) running.destroy(),
        }
        const gpa = l.pass.gpa;
        l.round.deinit();
        gpa.destroy(l);
    }
};
