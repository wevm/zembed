//! A shell or Python pass reconstructs its local frames up to the next unanswered call.
//! The journal supplies every prior file observation, including failed writes. A pass owns
//! no interpreter heap between waits and never calls a host handler under the volume lock.
const std = @import("std");
const volume = @import("files");
const shell = @import("shell");
const python = @import("python.zig");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Digest = volume.storage.Digest;
const Writer = std.Io.Writer;
/// The deepest level of the runtime's call tree, `max_depth` in src/abi/contract.zon.
const max_depth = 16;

pub const Language = enum { sh, py };
pub const Request = struct {
    source: Bytes,
    stdin: Bytes = "",
    argv: []const Bytes = &.{},
    /// Runs as `sh.exec` and `py.exec` do: an unknown command fails as in bash, and Python
    /// has no tools, so the only calls are the loads a lazy file waits on. Null leaves the
    /// field out of a spawned run's saved request.
    exec: ?bool = null,
};
pub const Reply = struct { value: Bytes, failed: bool = false };
/// A finished `exec` run's status and streams, which its caller reads without parsing JSON.
pub const Streams = struct { status: u8, stdout: Bytes, stderr: Bytes };
const Command = struct { status: u8, stderr: Bytes = "", stdout: Bytes = "" };
pub const Error = error{ OutOfMemory, Limit, InvalidJson, Unsupported, Diverged, Closed, Storage };

pub const Kind = enum {
    command,
    text,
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
            .text => _ = parse(Bytes, arena, value, .{}) catch return error.InvalidJson,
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
    issue: *const fn (*anyopaque, Kind, Bytes, Bytes) Error!?Reply,
    record: *const fn (*anyopaque, Reply) Error!void,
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
    /// An `exec` run's result once it ends, in the arena.
    streams: ?Streams = null,
    /// The root script of a cell, which `py.spawn` starts. Outside `exec`, its imports of
    /// modules the machine lacks yield the whole script as `py.command`.
    spawned: bool = false,

    pub fn run(p: *Pass, language: Language, input: Request) Error!?Bytes {
        if (input.argv.len > python.max_argv) return error.Unsupported;
        p.exec = input.exec orelse false;
        if (p.tree) |tree| {
            assert(tree.private);
            assert(tree.trace == null);
            tree.trace = .{ .context = p, .before = before, .after = after };
        }
        defer if (p.tree) |tree| {
            tree.trace = null;
        };
        return switch (language) {
            .sh => if (comptime @hasDecl(shell, "unavailable")) error.Unsupported else blk: {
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
        // The loads an operation waited on precede its observation, and the operation now
        // runs past them.
        if (kind == .file) {
            const load = Kind.load.key("fs.load", input);
            while (p.unread.len != 0 and std.mem.eql(u8, &p.unread[0].key, &load)) p.unread = p.unread[1..];
        }
        if (p.unread.len == 0) return p.issue(p.context, kind, name, input);
        const effect = p.unread[0];
        if (!std.mem.eql(u8, &kind.key(name, input), &effect.key)) return error.Diverged;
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
    // own budget, at most half of it, so the command stays within the script's bounds.
    fn runPython(p: *Pass, command_run: python.Invocation, call: shell.Call) Error!python.Execution {
        if (command_run.argv.len > python.max_argv) return error.Unsupported;
        if (p.depth >= max_depth) return error.Limit;
        const lent = call.fuel.* / 2;
        if (lent == 0) return error.Limit;
        var nested = command_run;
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
        defer running.destroy();
        const ended = while (!running.advance()) {
            if (p.interrupted(p.context)) break false;
        } else true;
        const left = running.fuelLeft();
        assert(left <= lent);
        call.fuel.* -= lent - left;
        // The shell's next slice ends the pass, as `run` does.
        if (!ended) return error.Closed;
        return running.finish();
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
            .tools = if (p.exec) null else .{ .context = p, .call = tool },
        };
    }

    fn tool(ctx: *anyopaque, name: Bytes, arg: ?Bytes, failed: *bool) ?Bytes {
        const p: *Pass = @ptrCast(@alignCast(ctx));
        if (p.stopped) return null;
        const input = std.json.Stringify.valueAlloc(p.arena, arg, .{}) catch {
            p.stop(error.OutOfMemory);
            return null;
        };
        const answer = p.request(.text, name, input) catch |err| {
            p.stop(err);
            return null;
        } orelse {
            p.stop(null);
            return null;
        };
        failed.* = answer.failed;
        return std.json.parseFromSliceLeaky(Bytes, p.arena, answer.value, .{}) catch {
            p.stop(error.InvalidJson);
            return null;
        };
    }

    fn command(ctx: ?*anyopaque, call: shell.Call, out: *Writer, err: *Writer) ?u8 {
        const p: *Pass = @ptrCast(@alignCast(ctx.?));
        if (p.stopped) return 0;
        // The shell then reports the unknown command as bash does.
        if (p.exec) return null;
        return p.execute(call, out, err) catch |failure| {
            p.stop(if (failure == error.WriteFailed) error.Limit else @errorCast(failure));
            return 0;
        };
    }

    fn execute(p: *Pass, call: shell.Call, out: *Writer, err: *Writer) (Error || Writer.Error)!u8 {
        const argv = call.argv;
        const name = argv[0];
        if (comptime python.available) {
            // `shell.inspect` reports these commands as utilities by the same function.
            if (p.py and shell.pythonCommand(argv)) {
                var result = try p.runPython(try p.pythonInvocation(call), call);
                defer result.deinit();
                try err.writeAll(result.stderr);
                try out.writeAll(result.stdout);
                return result.exit_code;
            }
        }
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
        const route = if (p.registered(p.context, name)) name else "sh.command";
        const reply = try p.request(.command, route, data.written()) orelse {
            p.stop(null);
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
        return std.json.parseFromSliceLeaky(volume.Reply, p.arena, answer.value, .{}) catch {
            p.stop(error.Diverged);
            return error.Busy;
        };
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
            std.json.Stringify.valueAlloc(p.arena, reply, .{})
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
