//! Host-facing cells over the cell run protocol. The backend owns execution and snapshots.
//! The host owns tool calls, timer deadlines and any effects it commits from a report.
const std = @import("std");
const backend = @import("backend");
const abi = @import("abi");
const volume = @import("files");
const shell = @import("shell");
const sdk_python = @import("python.zig");
const script = @import("script.zig");
const checkpoint_wire = @import("checkpoint.zig");
const has_scripts = !@hasDecl(shell, "unavailable") or sdk_python.available;
const guest = @import("guest_files.zig").Guest(Runtime.Files);
const net = @import("net.zig");
/// Network receipts beside private files. The Rust bridge reuses it for its own hosts.
pub const journal = @import("journal.zig");
/// The TypeScript renderer `Runtime.declarations` uses, for hosts that declare their own tools.
pub const declarations = sdk_declarations;
const sdk_declarations = @import("declarations.zig");
const sdk_search = @import("search.zig");
pub const stores = @import("stores.zig");
/// A read-only fs backend that serves a GitHub repository at a pinned commit.
pub const github = @import("github.zig");
/// A mount whose files an outside worker owns, with claim epochs and effect IDs.
pub const live = @import("live.zig");
/// The Zembed spec version this build implements and each checkpoint records. It changes
/// only with behavior a guest or host observes (specs/core/010-versioning).
pub const spec_version: u32 = abi.bounds.spec_version;
/// This build's engine fingerprint, which a checkpoint that holds a JavaScript realm records.
pub const fingerprint: u64 = backend.fingerprint;
const assert = std.debug.assert;
const is_wasm = @import("builtin").cpu.arch.isWasm();
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Arena = std.heap.ArenaAllocator;
const max_pending = 256;
// The VM issues low IDs. Scripts and nested realms share the upper range in each cell.
const first_leaf = 0x80000000;
const leaf_end = first_leaf + max_pending;
const max_output = 16 << 20;
/// The largest JSON context one cell accepts, in bytes.
const max_context = 1 << 20;
/// The most byte handles one cell accepts, and their names and data together, in bytes.
const max_handles = 256;
const max_bytes = 8 << 20;

/// Unset fields inherit the tool limit, then the machine ceiling.
pub const Limits = struct {
    memory_bytes: ?u64 = null,
    /// Zero inherits the ceiling. Each check adds 10,000 fuel to the initial 10,000.
    max_checks: ?u64 = null,
    /// Zero means no slicing. A tool slice bounds the interval between stops.
    slice: ?u64 = null,
    seed: ?u64 = null,

    fn cap(a: u64, b: u64) u64 {
        if (a == 0 or b == 0) return @max(a, b);
        return @min(a, b);
    }

    fn effective(base: Limits, request: Limits) Error!backend.Limits {
        const defaults: backend.Limits = .{};
        const heap = request.memory_bytes orelse base.memory_bytes orelse defaults.memory_bytes;
        const memory = @min(base.memory_bytes orelse heap, heap);
        const checks = request.max_checks orelse base.max_checks orelse defaults.max_checks;
        // The backend rounds smaller heaps up to one MiB.
        if (memory < 1 << 20) return error.OutOfMemory;
        return .{
            .memory_bytes = memory,
            .max_checks = cap(base.max_checks orelse 0, checks),
            .slice = cap(base.slice orelse 0, request.slice orelse 0),
            .seed = base.seed orelse request.seed orelse defaults.seed,
        };
    }
};

// The private workspace a Node cell reads and writes, from the runtime's permissions.
const Workspace = struct {
    cwd: ?[]const u8 = null,
    read: []const []const u8 = &.{},
    write: []const []const u8 = &.{},
};

/// Replaces `Date` and `performance.now()` in every run, for example with a replay journal.
/// Both readers return milliseconds. The host owns `context` for the runtime's lifetime.
pub const Clock = struct {
    context: ?*anyopaque = null,
    wall: *const fn (?*anyopaque) f64,
    monotonic: *const fn (?*anyopaque) f64,
};

/// Replaces `Math.random()` with numbers in [0, 1) and fills `crypto` byte requests in every run.
/// `bytes` returns false on failure. Without `number`, each number draws 53 bits from `bytes`.
/// The host owns `context` for the runtime's lifetime.
pub const Random = struct {
    context: ?*anyopaque = null,
    number: ?*const fn (?*anyopaque) f64 = null,
    bytes: *const fn (?*anyopaque, []u8) bool,
};

// A deterministic cell's answers and its replay cursor. Settles, synchronous tool calls and
// clock reads share them, so they live on the heap at an address the adapter and the engine
// keep across cell moves.
const Tape = struct {
    arena: Arena,
    answers: std.ArrayList(Cell.Answered) = .empty,
    /// The answers `spawn` replays, borrowed from its caller until it returns.
    replay: []const Cell.Answered = &.{},
    /// The next answer to replay. Settles, synchronous calls and clock runs advance it in the
    /// run's order. A clock run advances it after its last reading.
    cursor: u32 = 0,
    /// The reading of the clock run at the cursor that the next clock read replays, and the
    /// reads of that reading already replayed.
    reading: u32 = 0,
    used: u32 = 0,
    /// A synchronous call or a clock read differed from the answer at the cursor. The replay
    /// fails after the step.
    diverged: bool = false,
    /// A synchronous observation failed to record, so the answers no longer repeat the run.
    lost: bool = false,
    /// The readings of the open clock run, the last answer, until another answer or a take.
    readings: std.ArrayList(Cell.Reading) = .empty,
    /// The runtime's clock, or the host's real clock when null.
    clock: ?Clock,
    io: Io,

    // Copies the answer into the arena, so it never borrows the caller's or the bridge's bytes.
    fn keep(tape: *Tape, answer: Cell.Answered) Allocator.Error!void {
        assert(answer.clock.len == 0);
        const arena = tape.arena.allocator();
        try tape.answers.ensureUnusedCapacity(arena, 1);
        // Another answer closes the open clock run.
        tape.readings = .empty;
        var kept = answer;
        kept.call.tool = try arena.dupe(u8, answer.call.tool);
        kept.call.input = try arena.dupe(u8, answer.call.input);
        kept.value = try arena.dupe(u8, answer.value);
        if (answer.message) |message| kept.message = try arena.dupe(u8, message);
        tape.answers.appendAssumeCapacity(kept);
        assert(tape.answers.items.len != 0);
    }

    // Synchronous calls can follow the last settlement in the same VM step. Until spawn
    // returns, an extra call means divergence, never permission to run a new effect.
    fn syncReply(tape: *Tape, gpa: Allocator, made: Call) !Cell.Answered {
        assert(made.id == 0);
        assert(tape.replay.len != 0);
        errdefer tape.diverged = true;
        if (tape.diverged or tape.cursor == tape.replay.len) return error.Diverged;
        const recorded = tape.replay[tape.cursor];
        if (!recorded.sync or recorded.call.id != 0) return error.Diverged;
        if (!try Cell.sameCall(gpa, made, recorded.call)) return error.Diverged;
        try tape.keep(recorded);
        tape.cursor += 1;
        return recorded;
    }

    // The engine reads a deterministic cell's clock here at each `Date` or `performance.now()`
    // read. A replay returns the recorded readings in order. Past them, the host's clock runs.
    fn read(context: ?*anyopaque) callconv(.c) f64 {
        const tape: *Tape = @ptrCast(@alignCast(context.?));
        const ms = if (tape.cursor < tape.replay.len) tape.replayed() else tape.now();
        assert(std.math.isFinite(ms));
        assert(ms >= 0);
        tape.record(ms) catch {
            tape.lost = true;
        };
        return ms;
    }

    // Whole milliseconds, so the reads within one millisecond share a reading.
    fn now(tape: *const Tape) f64 {
        const ms = if (tape.clock) |clock| @floor(clock.wall(clock.context)) else ms: {
            const ns = Io.Clock.real.now(tape.io).nanoseconds;
            break :ms @as(f64, @floatFromInt(@divFloor(ns, std.time.ns_per_ms)));
        };
        return if (std.math.isFinite(ms) and ms >= 0) ms else 0;
    }

    // A read where the answers hold another kind of answer, or a reading past the clock run,
    // diverged. It reads the host's clock, so a busy loop still ends before the replay fails.
    fn replayed(tape: *Tape) f64 {
        assert(tape.cursor < tape.replay.len);
        if (tape.diverged) return tape.now();
        const run = tape.replay[tape.cursor].clock;
        if (tape.reading >= run.len) {
            tape.diverged = true;
            return tape.now();
        }
        const reading = run[tape.reading];
        if (reading.count == 0 or !std.math.isFinite(reading.ms) or reading.ms < 0) {
            tape.diverged = true;
            return tape.now();
        }
        tape.used += 1;
        if (tape.used == reading.count) {
            tape.used = 0;
            tape.reading += 1;
        }
        if (tape.reading == run.len) {
            tape.reading = 0;
            tape.cursor += 1;
        }
        return reading.ms;
    }

    // Reads in a row that return one millisecond share a reading, so a busy loop adds at most
    // one reading per millisecond it runs.
    fn record(tape: *Tape, ms: f64) Allocator.Error!void {
        const arena = tape.arena.allocator();
        const open = tape.readings.items.len != 0;
        if (open) {
            const last = &tape.readings.items[tape.readings.items.len - 1];
            if (last.ms == ms and last.count < std.math.maxInt(u32)) {
                last.count += 1;
                return;
            }
        } else try tape.answers.ensureUnusedCapacity(arena, 1);
        try tape.readings.append(arena, .{ .ms = ms, .count = 1 });
        // The open run is the last answer, and its slice follows the readings as they grow.
        if (open) {
            tape.answers.items[tape.answers.items.len - 1].clock = tape.readings.items;
        } else tape.answers.appendAssumeCapacity(.{ .clock = tape.readings.items });
        assert(tape.answers.items[tape.answers.items.len - 1].clock.len != 0);
    }
};

// The VM keeps this address across moves of the SDK cell. Only JSON crosses the bridge.
const Adapter = struct {
    allocator: Allocator,
    io: Io,
    random: ?Random = null,
    /// The owner's variables and the names this cell's view keeps.
    env: []const Runtime.Variable = &.{},
    names: Runtime.Names = &.{},
    workspace: Workspace = .{},
    files: ?Runtime.Files = null,
    enabled: bool = true,
    /// The owner's tools and the cell's grants, for synchronous actions.
    policy: ?*const Runtime.Policy = null,
    /// Synchronous tools this session turn keeps, by index into the owner's tools.
    kept: ?[]bool = null,
    /// The deterministic cell's answers, which record and replay its synchronous tool calls.
    tape: ?*Tape = null,
    /// A storage failure ends the host step even if the guest catches the file exception.
    failure: ?Error = null,
    /// A manual cell's synchronous call that no action answers waits on the host, as an
    /// asynchronous call does. An automatic cell denies it.
    manual: bool = false,
    /// The root run's ID, which scopes the IDs of the cell's Node file changes. A child cell
    /// takes its policy's `scope` instead. The cell owns the text.
    run_id: []const u8 = "",

    // A session turn that names its tools keeps only those synchronous tools.
    fn keep(self: *Adapter, gpa: Allocator, tools: ?Runtime.Names) Allocator.Error!void {
        const policy = self.policy orelse return;
        const names = tools orelse {
            if (self.kept) |kept| gpa.free(kept);
            self.kept = null;
            return;
        };
        const kept = self.kept orelse try gpa.alloc(bool, policy.shared.custom.len);
        self.kept = kept;
        for (policy.shared.custom, kept) |spec, *slot| slot.* = Runtime.contains(names, spec.name);
    }

    fn call(
        ctx: ?*anyopaque,
        input: [*]const u8,
        len: u32,
        output: [*]u8,
        capacity: u32,
    ) callconv(.c) u32 {
        const self: *Adapter = @ptrCast(@alignCast(ctx.?));
        var arena = Arena.init(self.allocator);
        defer arena.deinit();
        const gpa = arena.allocator();
        const Request = struct { []const u8, std.json.Value };
        const request = std.json.parseFromSliceLeaky(Request, gpa, input[0..len], .{}) catch
            return 0;
        var writer = Io.Writer.fixed(output[0..capacity]);
        self.answer(gpa, request[0], request[1], &writer) catch |err| {
            // The output holds the call that waits, which the cell reports to the host.
            if (err == error.Blocked) return backend.sync_blocked | @as(u32, @intCast(writer.buffered().len));
            switch (err) {
                error.Storage, error.OwnershipLost, error.Uncertain, error.Corrupt => |failure| self.failure = failure,
                error.WriteFailed, error.OutOfMemory => if (self.tape) |tape| {
                    tape.lost = true;
                },
                else => {},
            }
            return 0;
        };
        return @intCast(writer.buffered().len);
    }

    fn answer(
        self: Adapter,
        gpa: Allocator,
        op: []const u8,
        input: std.json.Value,
        out: *Io.Writer,
    ) !void {
        if (self.failure) |err| return err;
        if (eql(op, "fs")) return self.file(gpa, input, out);
        if (eql(op, "tool")) return self.tool(gpa, input, out);
        if (eql(op, "resume")) return self.resumed(gpa, input, out);
        return self.source(gpa, op, input, out);
    }

    /// Writes the call a blocked synchronous call waits on, which the host answers: its tool
    /// and its input as JSON text.
    fn blocked(tool_name: []const u8, input: []const u8, out: *Io.Writer) error{ Blocked, WriteFailed } {
        out.end = 0;
        try out.print("{{\"tool\":{f},\"input\":{f}}}", .{
            std.json.fmt(tool_name, .{}),
            std.json.fmt(input, .{}),
        });
        return error.Blocked;
    }

    /// Whether a replay recorded a wait at the cursor: an answer to a call, which the replay
    /// settles once the cell reports the call. A synchronous answer there answers at once.
    fn replayedWait(tape: *const Tape) bool {
        assert(tape.replay.len != 0);
        if (tape.cursor == tape.replay.len) return false;
        const recorded = tape.replay[tape.cursor];
        return !recorded.sync and recorded.call.id != 0 and recorded.clock.len == 0;
    }

    /// The call a blocked synchronous call made, run again with the host's answer, as
    /// `[answer, [op, input]]`. A tool's answer is its reply, so the action never runs. A file
    /// call waited on its backend, so it runs again and reads the answer that landed.
    fn resumed(self: Adapter, gpa: Allocator, input: std.json.Value, out: *Io.Writer) !void {
        if (input != .array or input.array.items.len != 2) return error.Denied;
        const reply = input.array.items[0];
        const made = input.array.items[1];
        if (reply != .object or made != .array or made.array.items.len != 2) return error.Denied;
        if (made.array.items[0] != .string) return error.Denied;
        const op = made.array.items[0].string;
        const message = reply.object.get("message");
        if (eql(op, "tool")) {
            if (message) |text| {
                if (text != .string) return error.Denied;
                return out.print("{{\"failed\":true,\"message\":{f}}}", .{std.json.fmt(text.string, .{})});
            }
            const value = reply.object.get("value") orelse return error.Denied;
            return out.print("{{\"value\":{f}}}", .{std.json.fmt(value, .{})});
        }
        if (!eql(op, "fs")) return error.Denied;
        // A rejected wait fails the file call as an I/O error.
        if (message != null) return out.writeAll("{\"error\":\"EIO\"}");
        return self.file(gpa, made.array.items[1], out);
    }

    fn file(self: Adapter, gpa: Allocator, input: std.json.Value, out: *Io.Writer) !void {
        const tape = self.tape orelse return self.fileReply(gpa, input, out);
        const made: Call = .{
            .id = 0,
            .tool = "fs.sync",
            .input = try std.json.Stringify.valueAlloc(gpa, input, .{}),
        };
        if (tape.replay.len != 0) {
            // The run waited on the backend here, and the replay settles that wait.
            if (replayedWait(tape)) return blocked("fs.load", made.input, out);
            const reply = try tape.syncReply(gpa, made);
            if (reply.message != null) return error.Denied;
            return out.writeAll(reply.value);
        }
        self.fileReply(gpa, input, out) catch |err| {
            // A wait records its answer when the host settles it, and the call runs again.
            if (err == error.Blocked) return err;
            try tape.keep(.{ .call = made, .sync = true, .message = "File failed" });
            return err;
        };
        try tape.keep(.{ .call = made, .sync = true, .value = out.buffered() });
    }

    fn fileReply(self: Adapter, gpa: Allocator, input: std.json.Value, out: *Io.Writer) !void {
        self.fileOp(gpa, input, out) catch |err| {
            // Node reads a file system error by its code. Any other failure stays a denial.
            const code: []const u8 = switch (err) {
                error.NotFound => "ENOENT",
                error.Exists => "EEXIST",
                error.NotDirectory => "ENOTDIR",
                error.IsDirectory => "EISDIR",
                error.NotEmpty => "ENOTEMPTY",
                error.Loop => "ELOOP",
                error.CrossDevice => "EXDEV",
                error.Busy => "EBUSY",
                // A backend still loads the path before any effect, so the call waits on it.
                error.Pending => {
                    const text = try std.json.Stringify.valueAlloc(gpa, input, .{});
                    return blocked("fs.load", text, out);
                },
                else => return err,
            };
            out.end = 0;
            return out.print("{{\"error\":\"{s}\"}}", .{code});
        };
    }

    fn source(
        self: Adapter,
        gpa: Allocator,
        op: []const u8,
        input: std.json.Value,
        out: *Io.Writer,
    ) !void {
        if (eql(op, "bytes")) {
            if (input != .integer or input.integer < 0) return error.Denied;
            if (input.integer > out.buffer.len / 2) return error.Denied;
            const bytes = try gpa.alloc(u8, @intCast(input.integer));
            // Without a random source, crypto reads the host's entropy, as Node does.
            if (self.random) |random| {
                if (!random.bytes(random.context, bytes)) return error.Denied;
            } else self.io.random(bytes);
            return std.json.Stringify.value(bytes, .{ .emit_strings_as_arrays = true }, out);
        }
        if (input != .null) return error.Denied;
        if (eql(op, "info")) {
            try out.print("{{\"connected\":{},", .{self.files != null});
            if (self.files != null) try out.writeAll("\"append\":true,");
            try out.writeAll("\"env\":{");
            var comma = false;
            for (self.env) |entry| {
                for (self.names) |name| {
                    if (eql(name, entry.name)) break;
                } else continue;
                if (comma) try out.writeByte(',');
                try out.print("{f}:{f}", .{
                    std.json.fmt(entry.name, .{}),
                    std.json.fmt(entry.value, .{}),
                });
                comma = true;
            }
            try out.writeByte('}');
            if (self.workspace.cwd) |cwd| {
                if (valid(cwd)) try out.print(",\"cwd\":{f}", .{std.json.fmt(cwd, .{})});
            }
            return out.writeByte('}');
        }
        return error.Denied;
    }

    // A reply wraps the value, so an action's own null stays distinct from a denial.
    fn tool(self: Adapter, gpa: Allocator, input: std.json.Value, out: *Io.Writer) !void {
        const policy = self.policy orelse return error.Denied;
        if (input != .array or input.array.items.len != 3) return error.Denied;
        const name = input.array.items[0];
        const method = input.array.items[1];
        if (name != .string or method != .string) return error.Denied;
        const index = for (policy.shared.custom, 0..) |spec, i| {
            if (spec.sync and eql(spec.name, name.string)) break i;
        } else return error.Denied;
        const spec = policy.shared.custom[index];
        if (!Runtime.contains(policy.grants.tools, spec.name)) return error.Denied;
        if (self.kept) |kept| if (!kept[index]) return error.Denied;
        if (policy.branch == null) return error.Denied;
        const handler = for (spec.actions) |item| {
            if (eql(item.name, method.string)) break item;
        } else {
            // A manual cell's host answers an action no handler supplies, as for an
            // asynchronous call.
            if (!self.manual) return error.Denied;
            const name_text = try gpa.print("{s}.{s}", .{ spec.name, method.string });
            const json = try std.json.Stringify.valueAlloc(gpa, input.array.items[2], .{});
            return blocked(name_text, json, out);
        };
        const json = try std.json.Stringify.valueAlloc(gpa, input.array.items[2], .{});
        const made: Call = .{
            .id = 0,
            .tool = try gpa.print("{s}.{s}", .{ spec.name, handler.name }),
            .input = json,
        };
        const tape = self.tape orelse return self.run(handler, made, gpa, out);
        // A replay returns the recorded reply without running the action.
        if (tape.replay.len != 0) {
            const recorded = try tape.syncReply(gpa, made);
            if (recorded.message != null) return out.writeAll("{\"failed\":true}");
            return out.print("{{\"value\":{s}}}", .{recorded.value});
        }
        const start = out.end;
        try self.run(handler, made, gpa, out);
        const reply = out.buffered()[start..];
        assert(reply.len != 0);
        const failed = std.mem.eql(u8, reply, "{\"failed\":true}");
        try tape.keep(.{
            .call = made,
            .sync = true,
            .value = if (failed) "null" else reply["{\"value\":".len .. reply.len - 1],
            .message = if (failed) "Tool failed" else null,
        });
    }

    fn run(self: Adapter, handler: Runtime.Action, made: Call, gpa: Allocator, out: *Io.Writer) !void {
        assert(made.id == 0);
        const reply = handler.run(handler.context, self.io, .{
            .runtime = self.policy.?.borrow(),
            .id = made.id,
            .name = made.tool,
            .input = made.input,
            .omitted = false,
            .allocator = gpa,
        }) catch return out.writeAll("{\"failed\":true}");
        switch (reply) {
            .value => |value| {
                if (!(std.json.validate(gpa, value) catch false))
                    return out.writeAll("{\"failed\":true}");
                return out.print("{{\"value\":{s}}}", .{value});
            },
            .message => return out.writeAll("{\"failed\":true}"),
        }
    }

    fn fileOp(self: Adapter, gpa: Allocator, input: std.json.Value, out: *Io.Writer) !void {
        const s = self.workspace;
        const files = self.files orelse return error.Denied;
        if (!self.enabled) return error.Denied;
        const op = try field(input, "op");
        // A rename and a hard link name two paths. Both need the write grant.
        const rename = eql(op, "rename") or eql(op, "link");
        const path = try field(input, if (rename) "from" else "path");
        if (eql(op, "read") or eql(op, "list")) {
            if (!allowed(s.read, path)) {
                // Traversal needs virtual ancestors, never a listing of their siblings.
                const above = valid(path) and (ancestor(s.read, path) or ancestor(s.write, path));
                if (eql(op, "read") and above) return out.writeAll("{\"kind\":\"dir\"}");
                // A directory above mounts lists the ones that lead to a grant.
                if (above) {
                    if (guest.workspace(files, gpa, input, out)) |_| return else |_| out.end = 0;
                }
                return out.writeAll("{\"kind\":\"none\",\"entries\":[]}");
            }
        } else {
            const known = for ([_][]const u8{
                "write",   "append",  "mkdir", "remove", "chmod", "chown", "utimes",
                "lutimes", "symlink",
            }) |name| {
                if (eql(op, name)) break true;
            } else false;
            if (!rename and !known) return error.Denied;
            if (!allowed(s.write, path)) return error.Denied;
            if (rename and !allowed(s.write, try field(input, "to"))) return error.Denied;
        }
        var view = files;
        view.operation = try self.operation(gpa, input);
        return guest.workspace(view, gpa, input, out);
    }

    /// The ID of a Node file change: the cell's scope, `#` and the change's number, which the
    /// guest's `fs` module counts in the heap. A snapshot keeps the count, and a blocked call
    /// runs again with its saved input, so a restore and a resume repeat the ID. An unnamed
    /// run has no scope, so its changes carry an empty ID, as its calls do.
    fn operation(self: Adapter, gpa: Allocator, input: std.json.Value) ![]const u8 {
        const number = input.object.get("change") orelse return "";
        if (number != .integer or number.integer <= 0) return error.Denied;
        const policy = self.policy orelse return "";
        const scope = if (policy.scope.len != 0) policy.scope else self.run_id;
        if (scope.len == 0) return "";
        return gpa.print("{s}#{d}", .{ scope, number.integer });
    }

    fn field(input: std.json.Value, key: []const u8) ![]const u8 {
        if (input != .object) return error.Denied;
        const value = input.object.get(key) orelse return error.Denied;
        if (value != .string) return error.Denied;
        return value.string;
    }

    fn eql(a: []const u8, b: []const u8) bool {
        return std.mem.eql(u8, a, b);
    }

    fn valid(path: []const u8) bool {
        if (eql(path, "/")) return true;
        if (path.len == 0 or path[0] != '/') return false;
        if (std.mem.findAny(u8, path, "\x00") != null) return false;
        var parts = std.mem.splitScalar(u8, path[1..], '/');
        while (parts.next()) |part| {
            if (part.len == 0 or eql(part, ".") or eql(part, "..")) return false;
        }
        return true;
    }

    fn allowed(roots: []const []const u8, path: []const u8) bool {
        if (under(&.{"/tmp"}, path)) return false;
        if (!valid(path)) return false;
        return under(roots, path);
    }

    fn ancestor(roots: []const []const u8, path: []const u8) bool {
        for (roots) |root| {
            if (valid(root) and under(&.{path}, root)) return true;
        }
        return false;
    }

    fn under(roots: []const []const u8, path: []const u8) bool {
        for (roots) |root| {
            if (!valid(root) or !std.mem.startsWith(u8, path, root)) continue;
            if (root.len == 1 or root.len == path.len or path[root.len] == '/') return true;
        }
        return false;
    }
};

const Language = backend.Language;
/// The stop of a manual cell or turn. `State.limit` names the bound of a `limited` stop.
pub const Status = enum { waiting, paused, ok, failed, limited };
/// The bound that stopped a run.
pub const Limit = enum { fuel, memory_bytes, operations, output_bytes };
/// Every exec returns a `Run` or one of these errors. `Diagnostics` holds each stop's details.
pub const ExecError = Runtime.Admission || error{ Failed, Denied, Limited } || Io.Cancelable;

/// A run that finished normally. Owns output and stored values until deinit.
/// A fresh run stores nothing. A session turn holds its own writes, the last for each key.
pub const Run = struct {
    output: []const Output = &.{},
    /// `console` lines in order. They share the output budget and never enter `output`.
    logs: []const Log = &.{},
    stored: []const Stored = &.{},
    /// JSON text of the top-level `return` value, or else of the last expression statement.
    /// Null when the script produced no value JSON can represent, such as `undefined`.
    value: ?[]const u8 = null,
    arena: Arena,

    pub fn deinit(run: *Run) void {
        run.arena.deinit();
        run.* = undefined;
    }
};

/// Details of the last exec that returned `Failed`, `Denied` or `Limited`. A revocation or
/// close that cancels a run clears it. Admission errors, caller cancellation and successful
/// runs leave it unchanged. The diagnostics own their slices until deinit.
pub const Diagnostics = struct {
    /// Set for `error.Failed`: a guest exception or an invalid nested request.
    failure: ?Failure = null,
    /// Set for `error.Denied`: the ungranted call, such as `fs.readText` or `js.exec`.
    tool: ?[]const u8 = null,
    /// Set for `error.Limited`.
    limit: ?Limit = null,
    /// Output before the stop. Empty after `error.Canceled`.
    output: []const Output = &.{},
    /// `console` lines before the stop. Empty after `error.Canceled`.
    logs: []const Log = &.{},
    /// This session turn's writes before the stop. Empty after `error.Canceled` and elsewhere.
    stored: []const Stored = &.{},
    arena: Arena,

    pub fn init(gpa: Allocator) Diagnostics {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(diag: *Diagnostics) void {
        diag.arena.deinit();
        diag.* = undefined;
    }

    // Copy the stop into this arena, so the details outlive the run's allocator.
    fn fill(diag: *Diagnostics, outcome: *const Outcome) Error!void {
        assert(outcome.ending != .ok);
        _ = diag.arena.reset(.retain_capacity);
        const arena = diag.arena;
        diag.* = .{ .arena = arena };
        const gpa = diag.arena.allocator();
        if (outcome.ending != .cancelled) {
            const items = try gpa.alloc(Output, outcome.output.len);
            for (outcome.output, items) |item, *copy| copy.* = try Outcome.copy(gpa, item);
            diag.output = items;
            const lines = try gpa.alloc(Log, outcome.logs.len);
            for (outcome.logs, lines) |line, *copy| copy.* = .{
                .level = line.level,
                .text = try gpa.dupe(u8, line.text),
            };
            diag.logs = lines;
            const entries = try gpa.alloc(Stored, outcome.stored.len);
            for (outcome.stored, entries) |entry, *copy| copy.* = .{
                .key = try gpa.dupe(u8, entry.key),
                .value = try gpa.dupe(u8, entry.value),
            };
            diag.stored = entries;
        }
        switch (outcome.ending) {
            .ok, .cancelled => {},
            .failed => |failure| diag.failure = .{
                .message = try gpa.dupe(u8, failure.message),
                .stack = if (failure.stack) |stack| try gpa.dupe(u8, stack) else null,
            },
            .denied => |name| diag.tool = try gpa.dupe(u8, name),
            .limited => |limit| diag.limit = limit,
        }
        assert(diag.output.len == 0 or outcome.ending != .cancelled);
        assert(diag.stored.len == 0 or outcome.ending != .cancelled);
    }
};

/// The room for one locale refusal: `locale `, a 16-byte tag and ` differs`.
const refusal_bytes = 32;
/// The trailer a snapshot of a runtime with locales ends with: per locale, sorted by tag, its
/// zero-padded 16-byte tag and the SHA-256 its header holds, then the count as a little-endian
/// u32 and this magic. A snapshot of a runtime without locales carries none.
const locale_magic = "ZEMBLOC1";
const locale_entry_bytes = 48;
const locale_tag_bytes = 16;
const locale_sum_at = 40;

/// Copies a host's locale files into `arena`, sorted by tag, after `backend.checkLocale`
/// accepts each. A tag given twice is an invalid locale too. `locales.builtin` returns as it
/// is, and each of its entries in another list is borrowed in place without the check.
fn ownLocales(arena: Allocator, given: []const Runtime.Locale) Error![]const backend.LocaleFile {
    if (given.len == 0) return &.{};
    // Wasm builds embed English alone, so they skip both shortcuts and link none of their code.
    if (comptime !is_wasm) {
        if (given.ptr == locales.builtin.ptr and given.len == locales.builtin.len) return backend.builtin_locales;
    }
    if (given.len > backend.max_locales) return error.InvalidLocale;
    const list = try arena.alloc(backend.LocaleFile, given.len);
    for (given, list) |item, *entry| {
        if (comptime !is_wasm) {
            if (builtinEntry(item)) {
                entry.* = .{ .tag = item.tag, .bytes = item.bytes };
                continue;
            }
        }
        try backend.checkLocale(item.bytes, item.tag);
        entry.* = .{ .tag = try arena.dupe(u8, item.tag), .bytes = try arena.dupe(u8, item.bytes) };
    }
    const order = struct {
        fn lessThan(_: void, a: backend.LocaleFile, b: backend.LocaleFile) bool {
            return std.mem.order(u8, a.tag, b.tag) == .lt;
        }
    };
    std.mem.sort(backend.LocaleFile, list, {}, order.lessThan);
    for (list[1..], list[0 .. list.len - 1]) |b, a| if (std.mem.eql(u8, a.tag, b.tag)) return error.InvalidLocale;
    assert(list.len == given.len);
    assert(list.len <= backend.max_locales);
    return list;
}

/// Whether `item` is an entry of `locales.builtin`, its bytes the embedded ones in place.
/// The same address and length hold the same bytes, so the entry needs no check or copy.
fn builtinEntry(item: Runtime.Locale) bool {
    comptime assert(!is_wasm);
    const order = struct {
        fn compare(tag: []const u8, entry: Runtime.Locale) std.math.Order {
            return std.mem.order(u8, tag, entry.tag);
        }
    };
    const at = std.sort.binarySearch(Runtime.Locale, locales.builtin, item.tag, order.compare) orelse return false;
    const known = locales.builtin[at].bytes;
    assert(std.mem.eql(u8, locales.builtin[at].tag, item.tag));
    assert(known.len >= 32 + locale_sum_at);
    return item.bytes.ptr == known.ptr and item.bytes.len == known.len;
}

/// Appends the locale trailer of `shared`'s locales to a snapshot, when it has any.
fn writeLocales(shared: *const Runtime.Shared, writer: *Io.Writer) Io.Writer.Error!void {
    const list = shared.locales.list;
    if (list.len == 0) return;
    assert(list.len <= backend.max_locales);
    for (list) |item| {
        var tag: [locale_tag_bytes]u8 = @splat(0);
        assert(item.tag.len <= locale_tag_bytes);
        @memcpy(tag[0..item.tag.len], item.tag);
        try writer.writeAll(&tag);
        try writer.writeAll(item.bytes[locale_sum_at..][0..32]);
    }
    try writer.writeInt(u32, @intCast(list.len), .little);
    try writer.writeAll(locale_magic);
}

/// Returns `snapshot` without its locale trailer once its locales match `shared`'s. Each saved
/// tag must hold the same SHA-256 here and no tag may be new, or the restore refuses with
/// `StaleSnapshot` and records the first cause in `shared.refusal`.
fn takeLocales(shared: *Runtime.Shared, snapshot: []const u8) Error![]const u8 {
    shared.refusal_len = 0;
    const current = shared.locales.list;
    const trailed = snapshot.len >= 12 and std.mem.eql(u8, snapshot[snapshot.len - 8 ..], locale_magic);
    const count: u32 = if (trailed) std.mem.readInt(u32, snapshot[snapshot.len - 12 ..][0..4], .little) else 0;
    if (trailed and (count == 0 or count > backend.max_locales)) return error.InvalidSnapshot;
    if (trailed and (snapshot.len - 12) / locale_entry_bytes < count) return error.InvalidSnapshot;
    const start = snapshot.len - (if (trailed) 12 + count * locale_entry_bytes else 0);
    const saved = snapshot[start .. snapshot.len - (if (trailed) @as(usize, 12) else 0)];
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const entry = saved[i * locale_entry_bytes ..][0..locale_entry_bytes];
        const tag = entry[0 .. std.mem.indexOfScalar(u8, entry[0..locale_tag_bytes], 0) orelse locale_tag_bytes];
        if (tag.len == 0) return error.InvalidSnapshot;
        for (tag) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return error.InvalidSnapshot;
        const here = for (current) |item| {
            if (std.mem.eql(u8, item.tag, tag)) break item;
        } else return refuse(shared, tag, "missing");
        if (!std.mem.eql(u8, here.bytes[locale_sum_at..][0..32], entry[locale_tag_bytes..])) return refuse(shared, tag, "differs");
    }
    for (current) |item| {
        var j: u32 = 0;
        const known = while (j < count) : (j += 1) {
            const entry = saved[j * locale_entry_bytes ..][0..locale_tag_bytes];
            const tag = entry[0 .. std.mem.indexOfScalar(u8, entry, 0) orelse locale_tag_bytes];
            if (std.mem.eql(u8, tag, item.tag)) break true;
        } else false;
        if (!known) return refuse(shared, item.tag, "extra");
    }
    assert(start <= snapshot.len);
    assert(shared.refusal_len == 0);
    return snapshot[0..start];
}

/// Records `locale TAG cause` as the runtime's refusal and returns `StaleSnapshot`.
fn refuse(shared: *Runtime.Shared, tag: []const u8, cause: []const u8) error{StaleSnapshot} {
    assert(tag.len <= locale_tag_bytes);
    const text = std.fmt.bufPrint(&shared.refusal, "locale {s} {s}", .{ tag, cause }) catch unreachable;
    shared.refusal_len = @intCast(text.len);
    assert(shared.refusal_len > 0);
    return error.StaleSnapshot;
}

/// A restore refused a checkpoint another release wrote. The name reports why: another
/// checkpoint format, another spec version, or another engine fingerprint.
pub const Incompatible = error{
    IncompatibleFormat,
    IncompatibleSpecVersion,
    IncompatibleFingerprint,
};

pub const Error = backend.Error || backend.ImageError || Incompatible || error{
    Busy,
    CapabilityDenied,
    Closed,
    Corrupt,
    Diverged,
    InvalidJson,
    InvalidLocale,
    InvalidReport,
    InvalidSnapshot,
    Limit,
    OwnershipLost,
    ReportLimit,
    SessionUnavailable,
    StaleSnapshot,
    Storage,
    TimerLimit,
    Uncertain,
    Unsupported,
};

/// Values and tool inputs use JSON text. Keys, names and error messages use plain UTF-8.
pub const Stored = struct { key: []const u8, value: []const u8 };
pub const Call = struct {
    id: u32,
    tool: []const u8,
    input: []const u8,
    /// No argument or explicit undefined, distinct from JSON null.
    omitted: bool = false,
    /// Only a timer has a delay. A tool may also have the name `setTimeout`.
    timer_ms: ?u32 = null,
    /// The call's stable operation ID: the run's ID, then the call number of each enclosing
    /// call from the root, then this call's number, joined by `/`. A replay, a restored
    /// checkpoint and a takeover issue the same ID, so a hand can deduplicate by it. Set on
    /// a manual cell's pending calls and call events and on an action's invocation.
    operation_id: []const u8 = "",
};
pub const Image = struct { data_url: []const u8, detail: []const u8 };
pub const Audio = struct { data_url: []const u8 };
/// Content for the model, from `text`, `image`, `audio`, `generatedImage` and `content`.
pub const Output = union(enum) { text: []const u8, image: Image, audio: Audio };
/// One `console` call: its method and its arguments joined with spaces.
pub const Log = struct {
    level: Level,
    text: []const u8,

    pub const Level = enum { debug, @"error", info, log, warn };
};
/// Select all session effects or one kind of call, output or state change.
pub const EventKind = enum {
    all,
    audio,
    image,
    log,
    message,
    notice,
    store,
    text,
    timer,
    timer_cleared,
    tool,
    yield,
};
/// A one-way message from `cell.emit`. `data` is JSON text, `null` when the guest passed none.
pub const Message = struct { name: []const u8, data: []const u8 };
pub const Event = union(enum) {
    call: Call,
    output: Output,
    store: Stored,
    cleared: u32,
    /// Shares the output budget of an automatic run but never enters its output.
    message: Message,
    /// A `console` line. Shares the output budget and enters the run's `logs`.
    log: Log,
    /// Text from `notify`, which Codex sends to the model at once. Shares the output budget
    /// but never enters a run's output.
    notice: []const u8,
    yield,

    fn kind(event: Event) EventKind {
        return switch (event) {
            .call => |call| if (call.timer_ms != null) .timer else .tool,
            .output => |item| switch (item) {
                .audio => .audio,
                .image => .image,
                .text => .text,
            },
            .store => .store,
            .cleared => .timer_cleared,
            .message => .message,
            .log => .log,
            .notice => .notice,
            .yield => .yield,
        };
    }

    /// The output budget an event takes: its payload bytes, at least one. Calls, stores,
    /// cleared timers and yields take none.
    fn charge(event: Event) u64 {
        return @max(1, switch (event) {
            .output => |item| switch (item) {
                .text => |text| text.len,
                .image => |image| image.data_url.len,
                .audio => |audio| audio.data_url.len,
            },
            .message => |message| message.name.len + message.data.len,
            .log => |line| line.text.len,
            .notice => |text| text.len,
            .call, .store, .cleared, .yield => return 0,
        });
    }
};
/// The full diagnostic includes the message and guest frames when the VM supplies them.
pub const Failure = struct {
    message: []const u8,
    stack: ?[]const u8 = null,

    fn from(text: []const u8) Failure {
        const end = std.mem.indexOf(u8, text, "\n    at ") orelse return .{ .message = text };
        return .{ .message = text[0..end], .stack = text };
    }
};

pub const State = struct {
    status: Status,
    events: []const Event = &.{},
    pending: []const Call = &.{},
    /// Set when the status is `failed`.
    @"error": ?Failure = null,
    /// Set when the status is `limited`.
    limit: ?Limit = null,
    /// Set when the status is `ok` and the run produced a value: its JSON text.
    value: ?[]const u8 = null,
};

/// A single-use binary input. The guest calls `take(name)` on `bytes` from `zembed:cell` once.
pub const Bytes = struct { name: []const u8, data: []const u8 };

pub const Options = struct {
    /// JSON metadata for ALL_TOOLS, independent of the compiled source.
    all_tools: []const u8 = "[]",
    /// Unique names, at most 256 handles and 8 MiB of names and data. The cell copies them, and
    /// a snapshot keeps only the handles the guest has not taken.
    bytes: []const Bytes = &.{},
    /// Immutable JSON text for this cell alone, read as `context` from `zembed:cell`.
    /// At most 1 MiB. Snapshots keep it. Null leaves `context` undefined.
    context: ?[]const u8 = null,
    /// Seed the clock and `Math.random` so a replay with the same answers repeats the run.
    /// Null reads the runtime's clock and random sources.
    deterministic: ?Deterministic = null,
    /// Erase TypeScript types before the run. Null follows `JavaScriptOptions.typescript`.
    typescript: ?bool = null,
    limits: Limits = .{},
    stored: []const Stored = &.{},
    /// Room for writes in addition to the initial values.
    storage_bytes: ?u32 = null,
    /// `manual` leaves each timer in `pending` for a host that owns time, and keeps a cell
    /// with nothing pending waiting instead of failing it.
    timers: Cell.Timers = .auto,
    /// Settle these answers from `Cell.takeAnswers` in order before `spawn` returns, with the
    /// same source, options and `deterministic`. A run that makes another call or ends first
    /// returns `error.Diverged`. A sync answer returns its reply to the guest's synchronous tool
    /// call, and a changed or missing one returns `error.Diverged`. A clock run returns its
    /// readings to the run's clock reads, and a read at another point returns `error.Diverged`.
    /// No tool or timer runs during the replay. A waiting first stop reports the values the
    /// cell holds as store events, as a restore does, and no other events.
    answers: []const Cell.Answered = &.{},
    /// Names the run and starts each operation ID of its calls. A replay with `answers` takes
    /// the recorded run's ID, and returns `error.Diverged` without one. A checkpoint keeps it.
    /// An ID that holds `/` returns `error.Unsupported`. Null takes 16 random hex digits.
    id: ?[]const u8 = null,
    /// A finished cell of the same runtime whose memory the new cell may take. Spawn always
    /// deinits it. A cell whose limits or image differ, or that holds a session, leaves its
    /// memory to the allocator, and the new cell opens fresh memory as without this option.
    previous: ?*Cell = null,
};

/// A repeatable cell. `Date` and `performance.now()` read the runtime's clock in whole
/// milliseconds, never earlier than `started_at`, a settled call's `now` or an earlier read, and
/// the cell records each reading in its answers. `performance.now()` counts from `started_at`,
/// and `Math.random` and crypto bytes draw from `seed`. A snapshot keeps the clock and the
/// generator.
pub const Deterministic = struct {
    /// A nonzero seed.
    seed: u64,
    /// Milliseconds since the Unix epoch.
    started_at: f64,
};

/// The host, grants and memory stay fixed for the life of the session.
pub const SessionOptions = struct {
    all_tools: []const u8 = "[]",
    /// Single-use binary inputs for the session's realm, as for `Options.bytes`.
    bytes: []const Bytes = &.{},
    /// Immutable JSON text for every turn of this session, as for `Options.context`.
    context: ?[]const u8 = null,
    limits: Limits = .{},
    stored: []const Stored = &.{},
    storage_bytes: ?u32 = null,
    host: ?Host = null,
};

pub const TurnOptions = struct {
    /// Erase TypeScript types before the turn. Null follows `JavaScriptOptions.typescript`.
    typescript: ?bool = null,
    limits: struct { max_checks: ?u64 = null, slice: ?u64 = null } = .{},
    /// Automatic turns may narrow the available tools. Include js to run the turn.
    tools: ?Runtime.Names = null,
    /// Only `exec` dispatches actions and events. A turn can narrow the session host.
    host: ?Host = null,
    /// Only `exec` fills it, when the turn returns `Failed`, `Denied` or `Limited`.
    diagnostics: ?*Diagnostics = null,
};

const CellContext = struct {
    allocator: Allocator,
    shared: *Runtime.Shared,
    policy: *const Runtime.Policy,
    config: Config = .{},
    interpreter: ?script.Language = null,

    const Config = struct {
        host: Host = .{},
        limits: Limits = .{},
        storage_bytes: ?u32 = null,
        max_report_bytes: u32 = 16 << 20,
        restore_memory_bytes: ?u64 = null,
    };

    /// A module is TypeScript unless the call or the runtime opts out.
    fn language(view: CellContext, typescript: ?bool) Language {
        return if (typescript orelse view.shared.typescript) .ts else .js;
    }

    fn check(view: CellContext) Error!void {
        if (view.shared.closed.isSet()) return error.Closed;
        if (view.interpreter != null) return;
        if (!view.shared.has_js) return error.CapabilityDenied;
        if (view.config.limits.max_checks == 0) return error.Limit;
    }

    fn owner(view: CellContext, job: ?*Runtime.Job) Error!void {
        const shared = view.shared;
        if (shared.stored == null and job == null) return;
        shared.mutex.lockUncancelable(shared.io);
        defer shared.mutex.unlock(shared.io);
        if (shared.stored) |store| try current(store);
        for (shared.overlays.items) |item| if (item.stored) |store| try current(store);
        if (job) |run| {
            if (run.landed != null) return error.StaleSnapshot;
            if (run.recovery_revision) |saved| {
                if (shared.revision() != saved) return error.StaleSnapshot;
            }
        }
    }

    // A script writes the private tree outside `apply`. Its edits since the last head publish
    // in one swap before its result, wait or checkpoint leaves the runtime, and a fenced owner
    // fails here with `OwnershipLost` (009-durability D1, D2, D3). The caller holds the lock.
    fn commit(shared: *Runtime.Shared) Error!void {
        const stored = shared.stored orelse return;
        stored.sync(&shared.tree.?) catch |err| switch (err) {
            error.OwnershipLost, error.Uncertain, error.Corrupt, error.OutOfMemory, error.Limit => |e| return e,
            else => return error.Storage,
        };
    }

    fn current(store: *stores.Owner) Error!void {
        store.current() catch |err| switch (err) {
            error.OwnershipLost, error.Uncertain, error.Corrupt, error.OutOfMemory => |e| return e,
            else => return error.Storage,
        };
    }

    fn scope(view: CellContext, request: ?Host) Error!Host {
        const allowed = view.config.host;
        const host = request orelse return allowed;
        if (host.actions and !allowed.actions) return error.CapabilityDenied;
        if (host.on_event != null and host.on_event != allowed.on_event)
            return error.CapabilityDenied;
        if (host.on_event != null) {
            if (host.context != allowed.context) return error.CapabilityDenied;
        }
        return host;
    }

    fn create(
        view: CellContext,
        options: SessionOptions,
        first: ?struct {
            source: []const u8,
            typescript: ?bool,
            deterministic: ?Deterministic = null,
            answers: []const Cell.Answered = &.{},
            timers: Cell.Timers = .auto,
            previous: ?*Cell = null,
            manual: bool = false,
            /// Name the run before the first step, with `id` or a random ID, so the step's
            /// file changes carry the run's ID.
            named: bool = false,
            id: ?[]const u8 = null,
        },
    ) Error!Cell {
        // The previous cell goes whether or not the new one takes its memory.
        var spare: ?backend.Cell = if (first) |turn| if (turn.previous) |old| blk: {
            // Only an independent cell of this machine, never replayed, thawed or poisoned.
            const lends = old.view.shared == view.shared and old.loop == null and
                old.tape == null and !old.restored and !old.poisoned;
            const raw = old.surrender();
            if (lends) break :blk raw;
            if (raw) |r| {
                var owned = r;
                owned.close();
            }
            break :blk null;
        } else null else null;
        defer if (spare) |*raw| raw.close();
        try view.check();
        var scoped = view;
        const base = view.config;
        scoped.config.host = try view.scope(options.host);
        const room = options.storage_bytes orelse base.storage_bytes orelse 1 << 20;
        const storage = @min(room, base.storage_bytes orelse room);
        var limits = try base.limits.effective(options.limits);
        limits.image = view.shared.image;
        limits.locales = &view.shared.locales;
        if (options.limits.max_checks != null) scoped.config.limits.max_checks = limits.max_checks;
        scoped.config.limits.slice = limits.slice;
        const gpa = view.allocator;
        for (options.stored) |entry| {
            if (!std.unicode.utf8ValidateSlice(entry.key)) return error.InvalidJson;
            if (!try std.json.validate(gpa, entry.value)) return error.InvalidJson;
        }
        if (!try std.json.validate(gpa, options.all_tools)) return error.InvalidJson;
        try validateInputs(gpa, options.context, options.bytes);
        const names = try view.policy.toolNames(gpa);
        defer gpa.free(names);
        var init: Io.Writer.Allocating = .init(gpa);
        defer init.deinit();
        // A first turn sets its stored values after the setup, so the setup a recycled cell
        // keeps stays valid while the store changes. A session reads them in its setup.
        const split = first != null and options.stored.len != 0;
        writeInit(&init.writer, .{
            .storage = storage,
            .options = options,
            .names = names,
            .policy = view.policy,
            .split = split,
        }) catch return error.OutOfMemory;
        const context = init.written();
        var stored_text: Io.Writer.Allocating = .init(gpa);
        defer stored_text.deinit();
        if (split) stored_text.writer.print("{f}", .{std.json.fmt(options.stored, .{})}) catch
            return error.OutOfMemory;
        const raw = blk: {
            if (spare) |*old| if (old.reusable(limits)) {
                old.recycle() catch break :blk try backend.Cell.open(limits);
                defer spare = null;
                break :blk old.*;
            };
            break :blk try backend.Cell.open(limits);
        };
        var cell = try Cell.init(scoped, raw);
        errdefer cell.deinit();
        if (first) |turn| {
            if (turn.deterministic) |seeded| {
                if (seeded.seed == 0) return error.Limit;
                if (!std.math.isFinite(seeded.started_at) or seeded.started_at < 0) return error.Limit;
                cell.raw.?.setDeterministic(seeded.seed, seeded.started_at);
                // The tape replays before the first step, which can make synchronous calls.
                (try cell.record()).replay = turn.answers;
            }
            // The first step already decides whether an idle cell keeps waiting, and whether an
            // unsupplied synchronous call waits on the host.
            cell.timers = turn.timers;
            cell.setManual(turn.manual);
            if (turn.named) try cell.nameRun(turn.id);
            cell.raw.?.stored = stored_text.written();
            defer cell.raw.?.stored = &.{};
            try cell.update(cell.raw.?.startWithLanguage(context, turn.source, view.language(turn.typescript)));
        } else {
            if (cell.raw.?.initSession(context) != .done) return error.SessionUnavailable;
            cell.current.status = .ok;
        }
        return cell;
    }

    const Init = struct {
        storage: u32,
        /// Leave the stored values out, for the cell to set after its setup.
        split: bool = false,
        options: SessionOptions,
        names: []const []const u8,
        policy: *const Runtime.Policy,
    };

    // The prelude's initializer reads this JSON once. Handles travel as base64 strings.
    fn writeInit(out: *Io.Writer, init: Init) Io.Writer.Error!void {
        const options = init.options;
        try out.print("{{\"ordered\":true,\"room\":{d},\"stored\":{f},\"all_tools\":{s}", .{
            init.storage,
            std.json.fmt(if (init.split) options.stored[0..0] else options.stored, .{}),
            options.all_tools,
        });
        try out.print(",\"grants\":{f}", .{std.json.fmt(init.names, .{})});
        // Granted synchronous tools answer through the host bridge.
        try out.writeAll(",\"sync\":[");
        var comma = false;
        for (init.policy.shared.custom) |spec| {
            if (!spec.sync or !Runtime.contains(init.policy.grants.tools, spec.name)) continue;
            if (comma) try out.writeByte(',');
            try out.print("{f}", .{std.json.fmt(spec.name, .{})});
            comma = true;
        }
        try out.writeByte(']');
        if (options.context) |attached| try out.print(",\"context\":{s}", .{attached});
        if (options.bytes.len != 0) try out.writeAll(",\"bytes\":{");
        for (options.bytes, 0..) |handle, i| {
            if (i != 0) try out.writeByte(',');
            try out.print("{f}:\"", .{std.json.fmt(handle.name, .{})});
            try std.base64.standard.Encoder.encodeWriter(out, handle.data);
            try out.writeByte('"');
        }
        if (options.bytes.len != 0) try out.writeByte('}');
        try out.writeByte('}');
    }

    // Fresh runs, manual cells and sessions share these bounds.
    fn validateInputs(gpa: Allocator, context: ?[]const u8, handles: []const Bytes) Error!void {
        if (context) |attached| {
            if (attached.len > max_context) return error.Limit;
            if (!try std.json.validate(gpa, attached)) return error.InvalidJson;
        }
        try validateBytes(handles);
    }

    fn validateBytes(handles: []const Bytes) Error!void {
        if (handles.len > max_handles) return error.Limit;
        var total: u64 = 0;
        for (handles) |handle| total += handle.name.len + handle.data.len;
        if (total > max_bytes) return error.Limit;
        for (handles, 0..) |handle, i| {
            if (!std.unicode.utf8ValidateSlice(handle.name)) return error.InvalidJson;
            for (handles[0..i]) |other| {
                if (std.mem.eql(u8, other.name, handle.name)) return error.InvalidJson;
            }
        }
        assert(handles.len <= max_handles);
        assert(total <= max_bytes);
    }

    fn thaw(view: CellContext, saved: []const u8, session: bool, request: Limits) Error!Cell {
        try view.check();
        const snapshot = try takeLocales(view.shared, saved);
        var limits = try view.config.limits.effective(.{
            .memory_bytes = request.memory_bytes orelse view.config.restore_memory_bytes,
            .max_checks = request.max_checks orelse 0,
            .slice = request.slice,
        });
        limits.image = view.shared.image;
        limits.locales = &view.shared.locales;
        const raw = if (session)
            try backend.Cell.thawSession(limits, snapshot)
        else
            try backend.Cell.thaw(limits, snapshot);
        var cell = try Cell.init(view, raw);
        errdefer cell.deinit();
        // Thaw recovers both halves of the unspent budget, including a paused slice.
        const vm = cell.raw.?.vm;
        vm.fuel = @min(vm.fuel, cell.raw.?.fuel);
        vm.fuel_overdraft = @min(vm.fuel_overdraft, cell.raw.?.fuel - vm.fuel);
        cell.raw.?.run.slice = Limits.cap(cell.raw.?.run.slice, limits.slice);
        assert(vm.fuel + vm.fuel_overdraft <= cell.raw.?.fuel);
        // A session turn reports only its own writes, so only a cell recovers its stores.
        cell.restored = !session;
        switch (cell.raw.?.run.phase) {
            // A blocked cell waits on its blocked call beside its other calls.
            .waiting, .blocked => {
                if (!cell.raw.?.writeWaiting()) return error.InvalidReport;
                try cell.update(.waiting);
                // The pending list carries the calls. Only the stored values become events.
                var kept: std.ArrayList(Event) = .empty;
                if (!session) for (cell.current.events) |event| if (event == .store)
                    try kept.append(cell.scratch.allocator(), event);
                cell.current.events = kept.items;
            },
            .paused => cell.recover_pending = true,
            .done => if (session) {
                cell.current.status = .ok;
            } else return error.InvalidSnapshot,
            else => return error.InvalidSnapshot,
        }
        return cell;
    }
};

/// How far a step took a run: `done` once it ended, `waiting` while host work is out, `idle` when
/// only the host's own calls remain, and `slice` after a bounded share of work.
pub const Progress = sdk_progress;
const sdk_progress = enum { done, waiting, idle, slice };

/// The answer to one work item: an action's answer, a hop's reply whose location and body the
/// run frees, or a fired timer.
pub const WorkReply = sdk_reply;
const sdk_reply = union(enum) { answer: Answer, fetched: Runtime.Network.Reply, fired };

/// A fresh run or session turn the host drives by step and settle (006-host-abi). After each
/// step the host runs `work()` however it likes and settles each token once. The caller owns
/// the steps and frees them with `deinit`, which drops any work still out.
pub const Steps = struct {
    shared: *Runtime.Shared,
    scratch: Arena,
    policy: Runtime.Policy = undefined,
    job: Runtime.Job = undefined,
    /// A fresh run's own cell. A turn borrows its session's.
    owned: Cell = undefined,
    cell: ?*Cell = null,
    session: ?*Session = null,
    machine: ?Runtime.Machine = null,
    outcome: ?Outcome = null,
    wake: Io.Event = .unset,
    attached: bool = false,
    /// A view's run holds one admission and charges its result to the enclosing call.
    metered: bool = false,

    fn init(shared: *Runtime.Shared) Error!*Steps {
        const steps = try shared.allocator.create(Steps);
        steps.* = .{ .shared = shared, .scratch = .init(shared.allocator) };
        assert(steps.machine == null);
        assert(steps.outcome == null);
        return steps;
    }

    fn attach(steps: *Steps) Error!void {
        assert(steps.cell != null);
        assert(steps.machine == null);
        steps.machine = try .init(steps.shared, &steps.job, steps.cell.?);
        steps.job.delivered = steps.job.host;
        steps.job.attach(&steps.wake);
        steps.attached = true;
    }

    fn stop(steps: *Steps, ending: Outcome.Ending) void {
        assert(steps.outcome == null);
        steps.outcome = .stopped(steps.shared.allocator, ending);
    }

    /// Stop the run for its caller. The next `step` returns `done` with a cancelled outcome,
    /// and a later settle changes nothing. A run that already ended keeps its outcome. A
    /// session's turn stops mid-run, so the session stays unavailable until a restore.
    pub fn cancel(steps: *Steps) void {
        if (steps.outcome == null) steps.stop(.cancelled);
        assert(steps.outcome != null);
    }

    pub fn deinit(steps: *Steps) void {
        const gpa = steps.shared.allocator;
        if (steps.attached) steps.job.detach();
        if (steps.machine) |*m| m.deinit();
        if (steps.session == null) if (steps.cell) |cell| cell.deinit();
        if (steps.metered) steps.shared.release();
        if (steps.outcome) |*outcome| outcome.deinit();
        steps.scratch.deinit();
        gpa.destroy(steps);
    }

    /// Run everything the core can do itself, then return. Close and revocation end the run.
    pub fn step(steps: *Steps) (Error || Io.Cancelable)!Progress {
        if (steps.outcome != null) return .done;
        const m = &steps.machine.?;
        const progress = m.step() catch |err| return steps.fail(err);
        if (progress == .done) steps.outcome = m.take();
        return progress;
    }

    /// The work reported since the last `take`, including hops a settle started. The host
    /// copies what it needs, then calls `take` before the next step.
    pub fn work(steps: *const Steps) []const Runtime.Work {
        const m = steps.machine orelse return &.{};
        return m.work.items;
    }

    /// Mark the reported work as taken.
    pub fn take(steps: *Steps) void {
        if (steps.machine) |*m| m.work.clearRetainingCapacity();
    }

    /// Settle one token. An unknown or settled token changes nothing.
    pub fn settle(steps: *Steps, token: u64, reply: WorkReply) (Error || Io.Cancelable)!void {
        const m = if (steps.machine) |*m| m else return;
        if (steps.outcome != null) return m.discard(reply);
        m.settle(token, reply) catch |err| {
            _ = try steps.fail(err);
        };
    }

    /// True while the token's call still waits for its reply.
    pub fn live(steps: *const Steps, token: u64) bool {
        if (steps.outcome != null) return false;
        return steps.machine.?.live(token);
    }

    fn fail(steps: *Steps, err: (Error || Io.Cancelable)) (Error || Io.Cancelable)!Progress {
        switch (err) {
            error.Closed => steps.stop(.cancelled),
            error.ReportLimit => steps.stop(.{ .limited = .output_bytes }),
            else => |other| return other,
        }
        return .done;
    }

    // The Zig SDK's driver: actions and hops on Io workers, timers on one deadline wait.
    fn drive(steps: *Steps) (Error || Io.Cancelable)!void {
        if (steps.outcome != null) return;
        const m = &steps.machine.?;
        var driver = Driver.init(steps.shared.allocator, steps.shared.io, &steps.wake);
        defer driver.deinit();
        while (true) {
            try driver.io.checkCancel();
            const progress = try steps.step();
            if (progress == .done) return;
            try driver.launch(m);
            if (progress == .slice) continue;
            driver.wait(m) catch |err| {
                if (try steps.fail(err) == .done) return;
            };
        }
    }

    /// The outcome once `step` returns `done`. Call it once.
    pub fn finish(steps: *Steps, diagnostics: ?*Diagnostics) ExecError!Run {
        const outcome = try steps.conclude();
        return outcome.finish(diagnostics);
    }

    /// Write the outcome once `step` returns `done`, as a guest's `js.exec` reads it. Call it
    /// once instead of `finish`.
    pub fn writeResult(steps: *Steps, out: *Io.Writer) ExecError!void {
        var outcome = try steps.conclude();
        defer outcome.deinit();
        outcome.write(out) catch return error.OutOfMemory;
    }

    fn conclude(steps: *Steps) ExecError!Outcome {
        var outcome = steps.outcome orelse return error.NotPaused;
        steps.outcome = null;
        if (steps.metered and outcome.ending != .cancelled) {
            var count = Io.Writer.Discarding.init(&.{});
            outcome.write(&count.writer) catch unreachable;
            if (!steps.job.charge(count.fullCount(), false)) {
                outcome.deinit();
                return error.Limit;
            }
        }
        if (steps.session) |session| {
            // A driver stop leaves the turn mid-run. A fuel or heap stop fails the session phase.
            const ended = steps.job.stop == null and steps.machine != null;
            if (ended and session.cell.raw.?.run.phase == .done) session.unavailable = false;
            assert(outcome.ending != .ok or !session.unavailable);
        }
        return outcome;
    }
};

pub const Sessions = struct {
    view: CellContext,

    /// The caller owns the session. The machine and grant slices must outlive it.
    pub fn create(self: Sessions, options: SessionOptions) Error!Session {
        return .{ .cell = try self.view.create(options, null) };
    }

    /// Restore under the same or tighter runtime policy. The session copies the snapshot.
    /// The snapshot carries no authority: the restoring runtime's view supplies it.
    /// Use `current` to settle outstanding calls without dispatching them again.
    pub fn restore(self: Sessions, snapshot: []const u8) Error!Session {
        return self.restoreWith(snapshot, .{});
    }

    /// Restore with a heap size and tighter budgets within the runtime's ceilings.
    pub fn restoreWith(self: Sessions, snapshot: []const u8, limits: Limits) Error!Session {
        return .{ .cell = try self.view.thaw(snapshot, true, limits) };
    }
};

/// A session owns one realm. Keep its address stable while a turn borrows it.
pub const Session = struct {
    cell: Cell,
    generation: u64 = 0,
    unavailable: bool = false,
    listeners: std.ArrayList(Listener) = .empty,
    next_id: u64 = 0,
    cursor: u32 = 0,

    const Listener = struct {
        id: u64,
        kind: EventKind,
        context: ?*anyopaque,
        notify: *const fn (?*anyopaque, Event) void,
    };

    /// Observe exec events in registration order before the host hook and tools.
    /// Borrow context until off or deinit. Event slices last only for the call.
    pub fn on(
        self: *Session,
        kind: EventKind,
        context: ?*anyopaque,
        notify: *const fn (?*anyopaque, Event) void,
    ) Error!u64 {
        try self.cell.view.check();
        if (self.listeners.items.len == std.math.maxInt(u32)) return error.Limit;
        if (self.next_id == std.math.maxInt(u64)) return error.Limit;
        const id = self.next_id;
        try self.listeners.append(self.cell.view.allocator, .{
            .id = id,
            .kind = kind,
            .context = context,
            .notify = notify,
        });
        self.next_id += 1;
        return id;
    }

    /// Remove one registration on this session, even during delivery. Ignore stale ids.
    pub fn off(self: *Session, id: u64) void {
        for (self.listeners.items, 0..) |listener, i| {
            if (listener.id != id) continue;
            _ = self.listeners.orderedRemove(i);
            if (i < self.cursor) self.cursor -= 1;
            return;
        }
    }

    fn emit(self: *Session, event: Event) void {
        // A listener may remove itself or append a listener for the next event.
        const end = self.next_id;
        const kind = event.kind();
        self.cursor = 0;
        while (self.cursor < self.listeners.items.len) {
            const listener = self.listeners.items[self.cursor];
            if (listener.id >= end) break;
            self.cursor += 1;
            if (listener.kind != .all and listener.kind != kind) continue;
            listener.notify(listener.context, event);
        }
    }

    pub fn deinit(self: *Session) void {
        self.listeners.deinit(self.cell.view.allocator);
        self.cell.deinit();
        self.* = undefined;
    }

    /// Drive one turn. The caller owns the run, including only this turn's writes.
    /// A stopped turn returns `Failed`, `Denied`, `Limited` or `Canceled` and fills
    /// `options.diagnostics`. A thrown exception leaves the session usable.
    pub fn exec(self: *Session, source: []const u8, options: TurnOptions) ExecError!Run {
        const steps = try self.begin(source, options);
        defer steps.deinit();
        try steps.drive();
        return steps.finish(options.diagnostics);
    }

    /// Start a turn the caller drives by step and settle, as `exec` drives it. The caller owns
    /// the steps and finishes them once `step` returns `done`.
    pub fn begin(self: *Session, source: []const u8, options: TurnOptions) ExecError!*Steps {
        const shared = self.cell.view.shared;
        try shared.io.checkCancel();
        const host = try self.cell.view.scope(options.host);
        const steps = try Steps.init(shared);
        errdefer steps.deinit();
        steps.policy = try shared.js.scoped.link.snapshot(steps.scratch.allocator(), .{
            .tools = options.tools,
        });
        if (!Runtime.contains(steps.policy.grants.languages, "js")) return error.Denied;
        steps.session = self;
        steps.cell = &self.cell;
        steps.job = .{
            .shared = shared,
            .session = self,
            .policy = &steps.policy,
            .actions = host.actions,
            .host = host,
        };
        self.start(source, options, true) catch |err| switch (err) {
            // An oversized first report stops the turn as one after a wait does.
            error.ReportLimit => {
                self.unavailable = true;
                steps.stop(.{ .limited = .output_bytes });
                return steps;
            },
            else => |other| return other,
        };
        // The automatic driver owns the session even across host callbacks. On cancellation
        // or a driver failure, only an explicit restore can recover the previous checkpoint.
        self.unavailable = true;
        try steps.attach();
        return steps;
    }

    /// The turn borrows the session until the next turn or session deinit.
    pub fn spawn(self: *Session, source: []const u8, options: TurnOptions) Error!Turn {
        _ = try self.cell.view.scope(options.host);
        try self.start(source, options, false);
        return .{ .session = self, .generation = self.generation };
    }

    fn start(self: *Session, source: []const u8, options: TurnOptions, automatic: bool) Error!void {
        const cell = &self.cell;
        try cell.view.check();
        if (self.unavailable or cell.raw.?.run.phase != .done) return error.SessionUnavailable;
        const caps = cell.view.config.limits;
        const limits = try caps.effective(.{
            .max_checks = options.limits.max_checks,
            .slice = options.limits.slice,
        });
        const slice = if (automatic and limits.slice == 0) 10_000 else limits.slice;
        if (cell.adapter) |adapter| {
            // A cached Node module must still respect this turn's grant.
            if (adapter.files != null) adapter.enabled = if (options.tools) |tools|
                Runtime.contains(tools, "fs")
            else
                true;
            try adapter.keep(cell.view.allocator, options.tools);
            adapter.manual = !automatic;
        }
        const gpa = cell.view.allocator;
        const names = if (options.tools) |tools| try gpa.print("{f}", .{std.json.fmt(tools, .{})}) else "";
        defer gpa.free(names);
        const status = cell.raw.?.turn(
            source,
            cell.view.language(options.typescript),
            limits.max_checks,
            slice,
            names,
        ) orelse return error.SessionUnavailable;
        self.generation += 1;
        cell.drop();
        cell.clearCalls();
        cell.recover_pending = false;
        errdefer self.unavailable = true;
        try cell.update(status);
    }

    /// Return the manual turn at a pause or wait, including after restore.
    pub fn current(self: *Session) ?Turn {
        if (self.unavailable) return null;
        return switch (self.cell.current.status) {
            .waiting, .paused => .{ .session = self, .generation = self.generation },
            .ok, .failed, .limited => null,
        };
    }

    /// Write an idle session or an active manual turn. The caller flushes the writer.
    pub fn snapshot(self: *Session, writer: *Io.Writer) Io.Writer.Error!void {
        if (self.cell.view.shared.closed.isSet()) return error.WriteFailed;
        if (self.unavailable) return error.WriteFailed;
        if (self.cell.raw.?.run.phase != .done and self.current() == null) return error.WriteFailed;
        try self.cell.raw.?.snapshot(writer);
        try writeLocales(self.cell.view.shared, writer);
    }
};

/// A manual turn borrows the session's cell. An old handle cannot advance another turn.
pub const Turn = struct {
    session: *Session,
    generation: u64,

    /// Abandoning an active turn invalidates the session, not any earlier snapshot.
    pub fn deinit(self: *Turn) void {
        if (self.generation == self.session.generation and self.session.current() != null)
            self.session.unavailable = true;
        self.* = undefined;
    }

    /// The session's cell while this turn is current, for hosts that step it with `advance`.
    pub fn cell(self: Turn) Error!*Cell {
        if (self.generation != self.session.generation or self.session.unavailable)
            return error.SessionUnavailable;
        return &self.session.cell;
    }

    /// The session owns the slices until the next step, turn or session deinit.
    pub fn state(self: Turn) State {
        const active = self.cell() catch return .{
            .status = .failed,
            .@"error" = .{ .message = "Session unavailable." },
        };
        return active.state();
    }

    /// Run the session's tools and timers until only the host's calls remain, as `Cell.next`.
    pub fn next(self: Turn) Cell.NextError!?State {
        const active = try self.cell();
        return active.next();
    }

    /// The turn's outcome once `next` returns null, as `Cell.result`.
    pub fn result(self: Turn, diagnostics: ?*Diagnostics) ExecError!Run {
        const active = try self.cell();
        return active.result(diagnostics);
    }

    pub fn proceed(self: Turn) Error!void {
        const active = try self.cell();
        active.proceed() catch |err| return self.failure(err);
    }

    pub fn resolve(self: Turn, answer: Cell.Resolution) Error!void {
        const active = try self.cell();
        active.resolve(answer) catch |err| return self.failure(err);
    }

    pub fn reject(self: Turn, answer: Cell.Rejection) Error!void {
        const active = try self.cell();
        active.reject(answer) catch |err| return self.failure(err);
    }

    fn failure(self: Turn, err: Error) Error {
        switch (err) {
            error.InvalidJson, error.UnknownCall, error.NotPaused => {},
            else => self.session.unavailable = true,
        }
        return err;
    }

    /// Write this turn's checkpoint. The caller flushes the writer.
    pub fn snapshot(self: Turn, writer: *Io.Writer) Io.Writer.Error!void {
        const active = self.cell() catch return error.WriteFailed;
        return active.snapshot(writer);
    }
};

/// A manual interpreter takes the same replay prefix as a JavaScript cell.
pub const ScriptOptions = struct {
    deterministic: ?Deterministic = null,
    answers: []const Cell.Answered = &.{},
    stdin: []const u8 = "",
    argv: []const []const u8 = &.{},
    /// Shell commands that go to the host as `sh.command`, though the runtime provides them,
    /// such as `grep`, at most 64. A script still finds its own functions, a builtin such as
    /// `echo`, and `sh` first. Python refuses them with `error.Unsupported`.
    host_commands: []const []const u8 = &.{},
    /// Names the run, as for `Options.id`.
    id: ?[]const u8 = null,
};

/// The deepest level of the call tree across JavaScript, the shell and Python.
const max_depth = abi.bounds.max_depth;

// A nested shell or Python run borrows from its caller as a child cell does: at most half the
// fuel left and heap within every enclosing ceiling. It repays the unspent fuel and all the
// heap when it ends, so siblings and deeper runs share the caller's one budget.
const Lender = union(enum) {
    /// A stopped cell, which lends from its tree or, without one, from its own fuel.
    cell: *backend.Cell,
    /// The tree of the cell that waits on a handler, retained until `repay`.
    tree: *backend.Cell.Tree,

    /// The least heap a loan runs a script in, as a child cell needs.
    const least_heap = 2 << 20;

    fn lend(self: Lender, limits: @FieldType(Runtime.Capabilities, "limits")) error{Limit}!backend.Cell.Loan {
        const loan = switch (self) {
            .cell => |cell| cell.lend(limits.memory_bytes, limits.fuel),
            .tree => |tree| tree.lend(limits.memory_bytes, limits.fuel),
        } catch return error.Limit;
        assert(loan.fuel <= limits.fuel);
        assert(loan.memory <= limits.memory_bytes);
        if (loan.memory < least_heap) {
            self.repay(loan, 0);
            return error.Limit;
        }
        if (self == .tree) self.tree.retain();
        return loan;
    }

    fn repay(self: Lender, loan: backend.Cell.Loan, spent: u64) void {
        assert(spent <= loan.fuel);
        switch (self) {
            .cell => |cell| cell.repay(loan, spent),
            .tree => |tree| tree.repay(loan, spent),
        }
    }

    // Ends a loan that `lend` returned, which retained a tree.
    fn close(self: Lender, loan: backend.Cell.Loan, spent: u64) void {
        self.repay(loan, spent);
        if (self == .tree) self.tree.release();
    }
};

/// The cell a guest's nested script borrows from, and the cell's level.
const Caller = struct { lender: Lender, depth: u8 };

// Each live script owns its journal independently of takeAnswers. Only the parent waiter
// lives in the JavaScript heap. The driver sees its current leaf in place of that waiter.
// An `exec` script that nothing checkpoints or replays keeps its interpreter in `live`.
const Script = struct {
    arena: Arena,
    language: script.Language,
    parent: ?u32,
    input: []const u8,
    observations: script.Journal = .{ .remaining = max_bytes },
    leaf: Call = undefined,
    kind: script.Kind = undefined,
    live: ?*script.Live = null,
    /// What `live` borrowed, which it repays when it ends.
    budget: Runtime.Stepping.Budget = undefined,
    /// The last step of `live` ended with its slice, not at a call.
    sliced: bool = false,

    const Saved = struct {
        language: script.Language,
        parent: ?u32,
        input: []const u8,
        history: []const script.Journal.Effect,
        leaf: Call,
        kind: script.Kind,
    };

    fn create(cell: *Cell, lang: script.Language, parent: ?u32, input: []const u8) Error!*Script {
        if (!Runtime.contains(cell.view.policy.grants.languages, @tagName(lang)))
            return error.CapabilityDenied;
        const gpa = cell.view.allocator;
        const s = try gpa.create(Script);
        s.* = .{ .arena = .init(gpa), .language = lang, .parent = parent, .input = "" };
        errdefer s.destroy(cell);
        s.input = try s.arena.allocator().dupe(u8, input);
        try cell.scripts.append(gpa, s);
        return s;
    }

    fn destroy(s: *Script, cell: *Cell) void {
        const gpa = s.arena.child_allocator;
        if (s.live) |running| {
            s.repay(cell, running.fuelLeft());
            running.destroy();
        }
        s.arena.deinit();
        gpa.destroy(s);
    }

    // The cell can have moved or ended since it lent, so a loan of its own goes back to where
    // the cell is now, and a cell that ended without a tree has nothing left to repay.
    fn repay(s: *Script, cell: *Cell, left: u64) void {
        const from = s.budget.lender orelse return;
        if (from == .tree) return s.budget.close(left);
        const raw = &cell.raw.?;
        const spent = s.budget.fuel - left;
        if (raw.tree) |tree| return tree.repay(s.budget.loan, spent);
        if (raw.run.phase == .waiting) raw.repay(s.budget.loan, spent);
    }

    fn save(s: *Script) Saved {
        assert(s.live == null);
        return .{
            .language = s.language,
            .parent = s.parent,
            .input = s.input,
            .history = s.observations.history(),
            .leaf = s.leaf,
            .kind = s.kind,
        };
    }

    fn restore(cell: *Cell, saved: Saved) Error!void {
        if (saved.kind == .file or saved.leaf.timer_ms != null) return error.InvalidSnapshot;
        if (saved.leaf.id < first_leaf) return error.InvalidSnapshot;
        if (!try std.json.validate(cell.view.allocator, saved.leaf.input)) return error.InvalidSnapshot;
        if (saved.leaf.id >= cell.next_leaf or cell.find(saved.leaf.id) != null)
            return error.InvalidSnapshot;
        if (saved.parent) |id| {
            const index = cell.find(id) orelse return error.InvalidSnapshot;
            const call = cell.calls.items[index];
            if (languageOf(call) != saved.language) return error.InvalidSnapshot;
            if (!std.mem.eql(u8, call.input, saved.input)) return error.InvalidSnapshot;
            cell.remove(index);
        } else if (cell.raw != null) return error.InvalidSnapshot;
        const s = try create(cell, saved.language, saved.parent, saved.input);
        for (saved.history) |effect| try s.observations.append(s.arena.allocator(), effect);
        try s.wait(cell, saved.kind, saved.leaf);
    }

    fn languageOf(call: Call) ?script.Language {
        if (!has_scripts) return null;
        if (std.mem.eql(u8, call.tool, "sh.exec")) return .sh;
        if (std.mem.eql(u8, call.tool, "py.exec")) return .py;
        return null;
    }

    fn wait(s: *Script, cell: *Cell, kind: script.Kind, call: Call) script.Error!void {
        assert(kind != .file);
        try cell.remember(call);
        s.leaf = cell.calls.items[cell.calls.items.len - 1];
        s.kind = kind;
        assert(s.leaf.id == call.id);
    }

    fn observe(s: *Script, kind: script.Kind, call: Call, reply: script.Reply) script.Error!void {
        try s.observations.append(s.arena.allocator(), .{
            .key = kind.key(call.tool, call.input),
            .reply = reply,
        });
    }

    const Frame = struct {
        cell: *Cell,
        s: *Script,
        file: Call = undefined,

        // The pass holds the owner's lock. A revocation or close that waits on it gets in
        // before the check, and a cancellation of the task that runs the pass ends it too.
        fn interrupted(ctx: *anyopaque) bool {
            const f: *Frame = @ptrCast(@alignCast(ctx));
            const view = f.cell.view;
            const shared = view.shared;
            if (shared.stopping.load(.acquire) != 0) {
                shared.mutex.unlock(shared.io);
                shared.letStop();
                shared.mutex.lockUncancelable(shared.io);
            }
            if (view.policy.closedLocked()) return true;
            shared.io.checkCancel() catch {
                // The run's driver reports the cancellation at its next check.
                shared.io.recancel();
                return true;
            };
            return false;
        }

        fn registered(ctx: *anyopaque, name: []const u8) bool {
            const f: *Frame = @ptrCast(@alignCast(ctx));
            const view = f.cell.view;
            return view.shared.answers(view.policy, name);
        }

        fn issue(
            ctx: *anyopaque,
            kind: script.Kind,
            name: []const u8,
            input: []const u8,
        ) script.Error!?script.Reply {
            const f: *Frame = @ptrCast(@alignCast(ctx));
            const cell = f.cell;
            if (kind != .file) {
                if (input.len > max_bytes) return error.Limit;
                const omitted = input.len == 0;
                const call: Call = .{
                    .id = try cell.newLeaf(),
                    .tool = name,
                    .input = if (omitted) "null" else input,
                    .omitted = omitted,
                };
                if (try f.replayed(kind, call)) |reply| return reply;
                try f.s.wait(cell, kind, call);
                return null;
            }
            f.file = .{ .id = 0, .tool = name, .input = input };
            const tape = cell.tape orelse return null;
            if (tape.replay.len == 0) return null;
            try f.loaded(input);
            const saved = tape.syncReply(cell.view.allocator, f.file) catch
                return error.Diverged;
            const scratch = cell.scratch.allocator();
            const parse = std.json.parseFromSliceLeaky;
            const reply = parse(script.Reply, scratch, saved.value, .{}) catch
                return error.Diverged;
            try f.s.observe(.file, f.file, reply);
            return reply;
        }

        // Load waits precede the observation they waited for, on the tape as in the history.
        // One operation can wait more than once, as a stat and then a read land. A replay
        // consumes each recorded load as a leaf without loading, then the observation.
        fn loaded(f: *Frame, input: []const u8) script.Error!void {
            const cell = f.cell;
            const tape = cell.tape orelse return;
            // Each wait took one leaf, so the waits never outnumber the script's leaves.
            for (0..max_pending) |_| {
                if (tape.cursor == tape.replay.len) return;
                const recorded = tape.replay[tape.cursor];
                if (recorded.sync or !std.mem.eql(u8, recorded.call.tool, "fs.load")) return;
                if (!std.mem.eql(u8, recorded.call.input, input)) return error.Diverged;
                const call: Call = .{ .id = try cell.newLeaf(), .tool = "fs.load", .input = input };
                _ = try f.replayed(.load, call) orelse return error.Diverged;
            }
            return error.Limit;
        }

        // A standalone script can consume consecutive answers in one pass. A JavaScript
        // parent needs the scheduler to advance its clock and settle sibling calls in order.
        fn replayed(f: *Frame, kind: script.Kind, call: Call) script.Error!?script.Reply {
            const cell = f.cell;
            if (cell.raw != null) return null;
            const tape = cell.tape orelse return null;
            if (tape.cursor == tape.replay.len) return null;
            const recorded = tape.replay[tape.cursor];
            if (recorded.sync or recorded.clock.len != 0 or recorded.now != null) return null;
            if (recorded.call.id != call.id) return null;
            const gpa = cell.view.allocator;
            if (!(Cell.sameCall(gpa, call, recorded.call) catch return error.Diverged))
                return error.Diverged;
            const arena = cell.scratch.allocator();
            const reply: script.Reply = if (recorded.message) |message| .{
                .value = try std.json.Stringify.valueAlloc(arena, message, .{}),
                .failed = true,
            } else .{ .value = recorded.value };
            if (!reply.failed) kind.validate(gpa, reply.value) catch return error.Diverged;
            try tape.keep(recorded);
            tape.cursor += 1;
            cell.settled += 1;
            try f.s.observe(kind, call, reply);
            return reply;
        }

        const calls: Runtime.ScriptCalls = .{
            .issue = issue,
            .record = record,
            .registered = registered,
            .interrupted = interrupted,
        };

        fn record(ctx: *anyopaque, reply: script.Reply) script.Error!void {
            const f: *Frame = @ptrCast(@alignCast(ctx));
            try f.s.observe(.file, f.file, reply);
            if (f.cell.tape) |tape| {
                const gpa = f.cell.view.allocator;
                const bytes = try std.json.Stringify.valueAlloc(gpa, reply, .{});
                defer gpa.free(bytes);
                try tape.keep(.{ .call = f.file, .sync = true, .value = bytes });
            }
        }
    };

    fn run(s: *Script, cell: *Cell) Error!?[]const u8 {
        const view = cell.view;
        const shared = view.shared;
        const policy = view.policy;
        if (s.live != null) return s.step(cell);
        var scratch = Arena.init(view.allocator);
        defer scratch.deinit();
        const parse = std.json.parseFromSliceLeaky;
        var input: script.Request = if (s.language == .sh and s.parent != null)
            .{ .source = parse([]const u8, scratch.allocator(), s.input, .{}) catch return error.InvalidJson }
        else
            parse(script.Request, scratch.allocator(), s.input, .{}) catch return error.InvalidJson;
        // An automatic run's script yields no call to a host, so it runs as `exec` does.
        if (!cell.manual) input.exec = true;
        if (input.exec == true and try s.begin(cell, input)) return s.step(cell);
        var frame: Frame = .{ .cell = cell, .s = s };
        shared.mutex.lockUncancelable(shared.io);
        defer shared.mutex.unlock(shared.io);
        if (policy.closedLocked()) return error.Closed;
        // A live wait can exchange edits through private overlays. A writable backend
        // would publish effects outside the journal.
        const tree = if (policy.files and shared.tree != null) &shared.tree.? else null;
        if (tree) |files| {
            if (!files.private or files.mounts.items.len != shared.overlays.items.len)
                return error.Unsupported;
        }
        // A script in a JavaScript cell borrows from it for each pass. A pass repeats the
        // passes before it, so only the pass that ends keeps what it spent.
        const lender: ?Lender = if (cell.raw) |*raw| .{ .cell = raw } else try policy.lender();
        const caller: ?Caller = if (lender) |from| .{ .lender = from, .depth = policy.depth } else null;
        const budget = try policy.scriptBudget(caller, false);
        var pass = try policy.scriptPass(scratch.allocator(), budget, &frame, Frame.calls);
        pass.tree = tree;
        pass.unread = s.observations.history();
        pass.spawned = s.parent == null;
        const ran = pass.run(s.language, input);
        // A pass that stops at a wait runs again from the start, so it spends nothing yet.
        const waits = if (ran) |value| value == null else |_| false;
        budget.close(if (waits) budget.fuel else pass.left);
        const result = try ran;
        // The script's edits commit before its wait or result reaches the host.
        try CellContext.commit(shared);
        const value = result orelse return null;
        const kept = cell.scratch.allocator();
        if (pass.streams) |streams| cell.streams = .{
            .status = streams.status,
            .stdout = try kept.dupe(u8, streams.stdout),
            .stderr = try kept.dupe(u8, streams.stderr),
        };
        return try kept.dupe(u8, value);
    }

    // Starts the script in place, or returns false for one that needs its journal: a tape
    // replays the cell, and a lazy file's load repeats the operation that waited.
    fn begin(s: *Script, cell: *Cell, input: script.Request) Error!bool {
        assert(s.live == null);
        assert(input.exec == true);
        const view = cell.view;
        const shared = view.shared;
        const policy = view.policy;
        shared.mutex.lockUncancelable(shared.io);
        defer shared.mutex.unlock(shared.io);
        if (policy.closedLocked()) return error.Closed;
        if (cell.tape != null or shared.lazy(policy)) return false;
        const lender: ?Lender = if (cell.raw) |*raw| .{ .cell = raw } else try policy.lender();
        const caller: ?Caller = if (lender) |from| .{ .lender = from, .depth = policy.depth } else null;
        const budget = try policy.scriptBudget(caller, true);
        errdefer budget.close(budget.fuel);
        var frame: Frame = .{ .cell = cell, .s = s };
        const pass = try policy.scriptPass(s.arena.allocator(), budget, &frame, Frame.calls);
        s.live = try policy.startLive(s.language, input, pass);
        s.budget = budget;
        return true;
    }

    // Runs the live script to its next call or its end. A root script stops after each slice,
    // so its host keeps control. A nested one runs on, since its caller waits for it.
    fn step(s: *Script, cell: *Cell) Error!?[]const u8 {
        const running = s.live.?;
        const shared = cell.view.shared;
        var frame: Frame = .{ .cell = cell, .s = s };
        running.pass.context = &frame;
        s.sliced = false;
        shared.mutex.lockUncancelable(shared.io);
        defer shared.mutex.unlock(shared.io);
        while (true) {
            if (Frame.interrupted(&frame)) return error.Closed;
            const reached = running.step();
            if (reached catch null == .sliced) {
                if (s.parent != null) continue;
                s.sliced = true;
                return null;
            }
            // The script's edits commit before its wait or result reaches the host.
            try CellContext.commit(shared);
            if (try reached == .waiting) return null;
            var execution = try running.finish();
            defer execution.deinit();
            const kept = cell.scratch.allocator();
            cell.streams = .{
                .status = execution.exit_code,
                .stdout = try kept.dupe(u8, execution.stdout),
                .stderr = try kept.dupe(u8, execution.stderr),
            };
            return try std.json.Stringify.valueAlloc(kept, .{
                .exitCode = execution.exit_code,
                .stderr = execution.stderr,
                .stdout = execution.stdout,
            }, .{});
        }
    }
};

// A checkpoint adds the driver's state to a VM snapshot. The VM already owns the pending
// calls, clock, generator, input handles and unused fuel. No event or call needs redelivery.
const Checkpoint = struct {
    binding: stores.Digest,
    workspace: []const u8,
    /// The root's run ID. Child frames save none.
    run: []const u8,
    parent: u32,
    call: u32,
    loan: ?u64,
    links: []const Link,
    vm: []const u8 = "",
    pending: []const u32,
    scripts: []const Script.Saved,
    next_leaf: u32,
    deterministic: bool,
    memory: u32,
    timers: Cell.Timers,
    settled: u64,
    calls: u32,
    bytes: u64,
    remaining: u32,
    output: []const Output,
    logs: []const Log,
    stored: []const Stored,
    answers: []const Cell.Answered,

    const Link = struct { local: u32, id: u32 };
    /// The magic and the format version, an ASCII digit (specs/core/010-versioning).
    const magic = "ZCP5";
    /// The magic, the spec version, the fingerprint and the frame count.
    const header = 4 + 4 + 8 + 4;
    const checksum = volume.storage.digest;

    // Refuse bytes another release wrote before reading the rest. The format decides where
    // the checksum lies, so it comes first. Returns the recorded fingerprint, 0 without a realm.
    fn compatible(data: []const u8) Error!u64 {
        if (data.len < 4 or !std.mem.startsWith(u8, data, magic[0..3])) return error.InvalidSnapshot;
        if (data[3] != magic[3]) return error.IncompatibleFormat;
        if (data.len < header + 32 or data.len > backend.Cell.max_snapshot_bytes)
            return error.InvalidSnapshot;
        const end = data.len - 32;
        if (!std.mem.eql(u8, &checksum(data[0..end]), data[end..])) return error.InvalidSnapshot;
        if (std.mem.readInt(u32, data[4..8], .little) != spec_version)
            return error.IncompatibleSpecVersion;
        const recorded = std.mem.readInt(u64, data[8..16], .little);
        if (recorded != 0 and recorded != fingerprint) return error.IncompatibleFingerprint;
        assert(recorded == 0 or recorded == fingerprint);
        return recorded;
    }

    /// The bytes of the record a staged apply leaves in its overlay: the root and revision it
    /// replaced, then the apply's digest.
    const landed_bytes = 32 + 4 + 32;

    // The caller holds the file lock. A takeover changes the token, not the committed roots.
    // With `before`, the overlay at that index binds the root its last staged apply replaced.
    fn bind(view: CellContext, before: ?u32) Error!stores.Digest {
        const shared = view.shared;
        if (view.policy.closedLocked()) return error.Closed;
        var data = Io.Writer.Allocating.init(view.allocator);
        defer data.deinit();
        const out = &data.writer;
        view.policy.grants.write(out) catch return error.OutOfMemory;
        checkpoint_wire.bindings(out, shared) catch return error.OutOfMemory;
        if (shared.tree) |*tree| {
            if (!tree.private or tree.mounts.items.len != shared.overlays.items.len)
                return error.Unsupported;
            if (shared.stored) |owner| {
                try CellContext.commit(shared);
                try storedRoot(out, owner);
            }
            for (shared.overlays.items, 0..) |item, index| {
                checkpoint_wire.string(out, item.path) catch return error.OutOfMemory;
                defer Runtime.Files.attempted(item.overlay, false);
                var scratch = Arena.init(view.allocator);
                defer scratch.deinit();
                const version = item.overlay.lowerVersion(scratch.allocator()) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.Storage,
                };
                const pin = version orelse return error.Unsupported;
                if (pin.len == 0) return error.Unsupported;
                checkpoint_wire.string(out, pin) catch return error.OutOfMemory;
                const owner = item.stored orelse continue;
                if (before != @as(u32, @intCast(index))) {
                    try storedRoot(out, owner);
                    continue;
                }
                const record = volume.overlay.Overlay.landed(&item.overlay.upper) orelse
                    return error.StaleSnapshot;
                if (record.len != landed_bytes) return error.StaleSnapshot;
                try CellContext.current(owner);
                out.writeAll(&owner.image.machine) catch return error.OutOfMemory;
                out.writeAll(&owner.image.binding) catch return error.OutOfMemory;
                out.writeAll(record[0..36]) catch return error.OutOfMemory;
            }
        }
        return checksum(data.written());
    }

    // The digest of the one staged apply that moved an overlay's stored root past the
    // checkpoint's, or null. Each overlay whose last edit is such an apply is tried alone, so
    // the result names exactly one apply, which the restored run must apply again.
    fn landed(saved: Checkpoint, view: CellContext) Error!?stores.Digest {
        const shared = view.shared;
        if (shared.tree == null) return null;
        for (shared.overlays.items, 0..) |item, index| {
            if (item.stored == null) continue;
            const record = volume.overlay.Overlay.landed(&item.overlay.upper) orelse continue;
            if (record.len != landed_bytes) continue;
            const note: stores.Digest = record[36..landed_bytes].*;
            const at: u32 = @intCast(index);
            if (std.mem.eql(u8, &saved.binding, &try bind(view, at))) return note;
        }
        return null;
    }

    fn storedRoot(out: *Io.Writer, owner: *stores.Owner) Error!void {
        try CellContext.current(owner);
        out.writeAll(&owner.image.machine) catch return error.OutOfMemory;
        out.writeAll(&owner.image.binding) catch return error.OutOfMemory;
        out.writeAll(&owner.image.root) catch return error.OutOfMemory;
        out.writeInt(u32, owner.image.revision, .little) catch return error.OutOfMemory;
    }

    fn capture(shared: *Runtime.Shared) Error![]const u8 {
        if (shared.stored != null or shared.tree == null or shared.revision() == 1) return "";
        return checkpoint_wire.workspace(shared, backend.Cell.max_snapshot_bytes);
    }

    // Never roll back a live tree. A fresh Brain may adopt the entire record only after
    // all other checks and allocations succeed, while no other driver uses the runtime.
    fn attach(saved: Checkpoint, cell: *Cell) Error!void {
        const shared = cell.view.shared;
        shared.mutex.lockUncancelable(shared.io);
        defer shared.mutex.unlock(shared.io);
        // A stored overlay may hold one committed apply past the checkpoint's root.
        const landed_note = if (std.mem.eql(u8, &saved.binding, &try bind(cell.view, null)))
            null
        else
            try saved.landed(cell.view) orelse return error.StaleSnapshot;
        if (shared.tree == null or shared.stored != null) {
            if (saved.workspace.len != 0) return error.StaleSnapshot;
        } else if (shared.revision() != 1) {
            const current = try capture(shared);
            defer shared.allocator.free(current);
            if (!std.mem.eql(u8, current, saved.workspace)) return error.StaleSnapshot;
        } else if (saved.workspace.len != 0) {
            if (shared.active.first != shared.active.last or shared.pending != 0) return error.Busy;
            try checkpoint_wire.install(shared, saved.workspace);
        }
        cell.loop.?.job.recovery_revision = shared.revision();
        cell.loop.?.job.landed = landed_note;
        cell.recovering = shared.tree != null;
        assert(landed_note == null or cell.recovering);
    }

    fn encode(saved: Checkpoint, cell: *Cell, data: *Io.Writer.Allocating) Error!void {
        checkpoint_wire.write(&data.writer, saved, has_scripts) catch return error.OutOfMemory;
        const at = data.written().len;
        if (at > backend.Cell.max_snapshot_bytes) return error.Limit;
        data.writer.writeInt(u32, 0, .little) catch return error.OutOfMemory;
        if (cell.raw) |*raw| {
            raw.snapshotBranch(&data.writer) catch return error.Limit;
            writeLocales(cell.view.shared, &data.writer) catch return error.OutOfMemory;
        }
        const end = data.written().len;
        if (end + 32 > backend.Cell.max_snapshot_bytes) return error.Limit;
        std.mem.writeInt(u32, data.written()[at..][0..4], @intCast(end - at - 4), .little);
    }

    fn restore(view: CellContext, data: []const u8, replies: []const Cell.Delivery) Error!Cell {
        try view.check();
        const recorded = try compatible(data);
        const count = std.mem.readInt(u32, data[16..20], .little);
        var rest = data[header .. data.len - 32];
        var arena = Arena.init(view.allocator);
        defer arena.deinit();
        const saved = try checkpoint_wire.read(Checkpoint, arena.allocator(), &rest, has_scripts);
        if (count == 0 or count - 1 > saved.calls) return error.InvalidSnapshot;
        if (saved.call != 0 or saved.parent != 0 or saved.links.len != 0) return error.InvalidSnapshot;
        if (saved.run.len != 0 and !journal.valid(saved.run)) return error.InvalidSnapshot;
        // A checkpoint records the fingerprint exactly when one of its frames holds a realm.
        // Child frames are JavaScript, so only a lone interpreter root holds none.
        if ((recorded != 0) != (saved.vm.len != 0 or count > 1)) return error.InvalidSnapshot;
        var cell = try saved.open(view);
        errdefer cell.deinit();
        cell.run_id = try view.allocator.dupe(u8, saved.run);
        cell.unnamed = saved.run.len == 0;
        cell.named();
        const loop = try cell.start();
        const m = &loop.machine;
        try saved.recover(m.root());
        const limits = view.policy.grants.limits;
        var available = limits.fuel;
        if (saved.loan) |fuel| {
            if (fuel > available or cell.raw == null) return error.InvalidSnapshot;
            available -= fuel;
            loop.job.meter.tree = try backend.Cell.Tree.create(limits.memory_bytes, fuel, view.shared.image, &view.shared.locales);
        }
        // Recover the policy from the actual parent waiter, never from a serialized grant.
        while (m.nodes.items.len < count) {
            const frame = try checkpoint_wire.read(Checkpoint, arena.allocator(), &rest, has_scripts);
            if (frame.parent >= m.nodes.items.len or frame.workspace.len != 0 or frame.run.len != 0)
                return error.InvalidSnapshot;
            const parent = m.nodes.items[frame.parent];
            const index = parent.cell.find(frame.call) orelse return error.InvalidSnapshot;
            const call = parent.cell.calls.items[index];
            if (!std.mem.eql(u8, call.tool, "js.exec") or m.flying(parent, call.id)) return error.InvalidSnapshot;
            const loan = frame.loan orelse return error.InvalidSnapshot;
            if (loan > available or parent.job.meter.tree == null) return error.InvalidSnapshot;
            available -= loan;
            if (parent.job.policy.depth >= 16) return error.InvalidSnapshot;
            if (!std.mem.eql(u8, &frame.binding, &saved.binding)) return error.InvalidSnapshot;
            const refused = m.spawn(parent, call, &frame) catch |err| switch (err) {
                error.Canceled => unreachable,
                else => |failure| return failure,
            };
            if (refused) return error.InvalidSnapshot;
        }
        if (rest.len != 0) return error.InvalidSnapshot;
        try loop.expose(true);
        if (replies.len != 0) try cell.queue(replies);
        try saved.attach(&cell);
        return cell;
    }

    fn open(saved: Checkpoint, view: CellContext) Error!Cell {
        if (saved.calls > max_pending or saved.bytes > 64 << 20 or saved.remaining > max_output)
            return error.InvalidSnapshot;
        if (saved.settled > std.math.maxInt(u32)) return error.InvalidSnapshot;
        if (saved.next_leaf < first_leaf or saved.next_leaf > leaf_end)
            return error.InvalidSnapshot;
        if (saved.pending.len > max_pending or saved.scripts.len > saved.pending.len)
            return error.InvalidSnapshot;
        var cell = if (has_scripts and view.interpreter != null) blk: {
            if (saved.vm.len != 0 or saved.scripts.len != 1) return error.InvalidSnapshot;
            if (saved.scripts[0].language != view.interpreter.?) return error.InvalidSnapshot;
            break :blk Cell{
                .view = view,
                .scratch = .init(view.allocator),
                .current = .{ .status = .waiting },
                .steps = 1,
            };
        } else try view.thaw(saved.vm, false, .{ .memory_bytes = saved.memory });
        errdefer cell.deinit();
        if (cell.current.status != .waiting) return error.InvalidSnapshot;
        if (has_scripts and cell.raw == null and saved.deterministic) _ = try cell.record();
        if ((cell.tape != null) != saved.deterministic) return error.InvalidSnapshot;
        cell.next_leaf = saved.next_leaf;
        if (has_scripts) for (saved.scripts) |s| try Script.restore(&cell, s);
        // A sibling can advance more than once. Its new leaf follows all older calls,
        // regardless of the order in which the parent started its children.
        cell.compactCalls();
        if (cell.calls.items.len != saved.pending.len) return error.InvalidSnapshot;
        for (saved.pending, 0..) |id, i| {
            const at_call = cell.find(id) orelse return error.InvalidSnapshot;
            if (at_call < i) return error.InvalidSnapshot;
            std.mem.swap(Call, &cell.calls.items[i], &cell.calls.items[at_call]);
            if (i != at_call) cell.reordered = true;
        }
        cell.current.events = &.{};
        cell.restored = false;
        cell.setManual(true);
        cell.timers = saved.timers;
        cell.settled = saved.settled;
        return cell;
    }

    fn recover(saved: Checkpoint, node: *Runtime.Machine.Node) Error!void {
        const cell = node.cell;
        // Skip the saved report on the first pass, including command lookup. The first
        // settlement advances the report number and makes the next one eligible.
        node.seen = cell.steps;
        const meter = &node.job.meter;
        meter.calls = saved.calls;
        meter.bytes = saved.bytes;
        meter.remaining = saved.remaining;
        if (saved.links.len > saved.pending.len) return error.InvalidSnapshot;
        try node.links.appendSlice(cell.view.allocator, saved.links);
        const outcome = &node.outcome;
        const gpa = outcome.arena.allocator();
        for (saved.output) |item| try outcome.items.append(gpa, try Outcome.copy(gpa, item));
        for (saved.logs) |line| try outcome.lines.append(gpa, .{
            .level = line.level,
            .text = try gpa.dupe(u8, line.text),
        });
        for (saved.stored) |entry| {
            if (!try std.json.validate(gpa, entry.value)) return error.InvalidSnapshot;
            try outcome.store(entry);
        }
        for (saved.answers) |answer| {
            const tape = cell.tape orelse return error.InvalidSnapshot;
            if (!try std.json.validate(gpa, answer.call.input)) return error.InvalidSnapshot;
            if (!try std.json.validate(gpa, answer.value)) return error.InvalidSnapshot;
            if (answer.clock.len == 0) {
                try tape.keep(answer);
            } else {
                const alloc = tape.arena.allocator();
                try tape.answers.append(alloc, .{ .clock = try alloc.dupe(Cell.Reading, answer.clock) });
            }
        }
    }
};

pub const Cell = struct {
    view: CellContext,
    raw: ?backend.Cell = null,
    scripts: std.ArrayList(*Script) = .empty,
    next_leaf: u32 = first_leaf,
    /// The run's ID, which starts every operation ID of the call tree. The cell owns it.
    run_id: []const u8 = "",
    /// A raw restore's run keeps no name, so its calls carry an empty operation ID instead
    /// of a fresh one that a Hand would take for a new operation. A checkpoint keeps it so.
    unnamed: bool = false,
    poisoned: bool = false,
    scratch: Arena,
    // Slots stay in issue order. A removal leaves a hole until half the slots are dead.
    // The ABI cursor names a prefix of both lists within one generation.
    calls: std.ArrayList(Call) = .empty,
    reordered: bool = false,
    removed: std.ArrayList(u32) = .empty,
    generation: u64 = 0,
    current: State = .{ .status = .paused },
    recover_pending: bool = false,
    /// A manual cell checks ownership before host-driven steps. Named automatic runs report
    /// a fenced network request through its promise instead.
    manual: bool = false,
    /// Guard the workspace through the first step after a restored reply.
    recovering: bool = false,
    /// Set by `restore`. The cell waits without a pending call instead of failing, and its
    /// first wait reports the values it stored before the snapshot as store events.
    restored: bool = false,
    adapter: ?*Adapter = null,
    /// The `next` loop's run and driver, made on the first `next` and kept until deinit.
    loop: ?*Loop = null,
    /// Counts reports and settlements, so the loop reads each report once and needs an answer.
    steps: u64 = 0,
    settled: u64 = 0,
    timers: Timers = .auto,
    /// Only a deterministic cell records, since only its run repeats from the same answers.
    tape: ?*Tape = null,
    /// A finished `exec` script's status and streams, in the scratch arena.
    streams: ?script.Streams = null,
    /// The job of the machine that drives the cell. A script entered in the cell charges its
    /// reply to the job's meter, as `Machine.interpret` charges a script it runs itself.
    job: ?*Runtime.Job = null,

    fn spawnScript(view: CellContext, source: []const u8, options: ScriptOptions) Error!Cell {
        const left = options.host_commands;
        if (left.len > script.max_host_commands) return error.Unsupported;
        if (left.len != 0 and view.interpreter != .sh) return error.Unsupported;
        const request: script.Request = .{
            .source = source,
            .stdin = options.stdin,
            .argv = options.argv,
            .host_commands = if (left.len == 0) null else left,
        };
        return spawnRequest(view, request, options);
    }

    fn spawnRequest(view: CellContext, request: script.Request, options: ScriptOptions) Error!Cell {
        if (!has_scripts) return error.Unsupported;
        try view.check();
        if (options.answers.len != 0 and options.deterministic == null) return error.Limit;
        // A replay must issue the recorded run's operation IDs, so it repeats the run's `id`.
        if (options.answers.len != 0 and options.id == null) return error.Diverged;
        const gpa = view.allocator;
        var cell: Cell = .{ .view = view, .scratch = .init(gpa), .manual = true };
        errdefer cell.deinit();
        try cell.nameRun(options.id);
        if (options.deterministic) |seeded| {
            if (seeded.seed == 0 or !std.math.isFinite(seeded.started_at) or seeded.started_at < 0)
                return error.Limit;
            (try cell.record()).replay = options.answers;
        }
        const input = try std.json.Stringify.valueAlloc(gpa, request, .{ .emit_null_optional_fields = false });
        defer gpa.free(input);
        const s = try Script.create(&cell, view.interpreter.?, null, input);
        try cell.runScript(s);
        if (options.answers.len != 0) try cell.replay();
        return cell;
    }

    // The adapter turns a manual cell's unsupplied synchronous call into a wait on the host.
    fn setManual(cell: *Cell, manual: bool) void {
        cell.manual = manual;
        if (cell.adapter) |adapter| adapter.manual = manual;
    }

    fn enter(cell: *Cell, index: u32, lang: script.Language) Error!void {
        const call = cell.calls.items[index];
        const s = try Script.create(cell, lang, call.id, call.input);
        if (cell.tape) |tape| {
            const gpa = cell.view.allocator;
            const input = try std.json.Stringify.valueAlloc(gpa, call, .{});
            defer gpa.free(input);
            const start_call: Call = .{ .id = 0, .tool = "script.start", .input = input };
            if (tape.replay.len == 0) {
                try tape.keep(.{ .sync = true, .call = start_call });
            } else _ = try tape.syncReply(gpa, start_call);
        }
        cell.remove(index);
        try cell.runScript(s);
    }

    fn runScript(cell: *Cell, s: *Script) Error!void {
        errdefer cell.poisoned = true;
        _ = cell.scratch.reset(.retain_capacity);
        cell.current = .{ .status = .waiting };
        // An automatic run's script rejects its call as `Job.python` does, not the run.
        // A nested script past a bound rejects with `Limit` in a manual cell too, as a guest's
        // nested call does whatever the cell's mode.
        const refused = !cell.manual and s.parent != null;
        var failed = false;
        const ran = s.run(cell) catch |err| switch (err) {
            error.Limit => if (s.parent != null) failure: {
                failed = true;
                break :failure "\"Limit\"";
            } else return err,
            error.Unsupported => if (refused) failure: {
                failed = true;
                break :failure "\"Tool failed\"";
            } else return err,
            else => return err,
        };
        const streams = ran orelse {
            if (s.sliced) {
                assert(cell.raw == null);
                cell.current = .{ .status = .paused };
                cell.steps += 1;
                return;
            }
            const events = try cell.scratch.allocator().alloc(Event, 1);
            events[0] = .{ .call = s.leaf };
            cell.current = .{ .status = .waiting, .events = events };
            cell.steps += 1;
            return;
        };
        const parent = s.parent;
        const at = std.mem.indexOfScalar(*Script, cell.scripts.items, s).?;
        _ = cell.scripts.orderedRemove(at);
        s.destroy(cell);
        if (parent) |id| {
            // A reply past the call tree's exchange rejects its call, as a machine's script does.
            const charged = failed or cell.job == null or cell.job.?.charge(streams.len, false);
            const reply = if (charged) streams else "\"Limit\"";
            try cell.update(try cell.raw.?.resolve(id, reply, failed or !charged));
        } else {
            cell.current = .{ .status = .ok, .value = streams };
            cell.steps += 1;
        }
    }

    fn init(view: CellContext, raw: backend.Cell) Error!Cell {
        var cell: Cell = .{
            .view = view,
            .raw = raw,
            .scratch = .init(view.allocator),
        };
        errdefer cell.deinit();
        // A thawed deterministic cell keeps recording. `create` records for a fresh one.
        if (raw.vm.deterministic) _ = try cell.record();
        cell.raw.?.setSources(view.shared.sources());
        // Web and Node images supply a module loader before the prelude starts. A custom esnext
        // image can supply one too, but it has no binding to take the adapter.
        const policy = view.policy;
        const private = policy.files and raw.vm.realm.modules != 0 and backend.image_library.lib != 0;
        // Web and Node images take the adapter, so their crypto reads the runtime's random source.
        if (!private and !cell.raw.?.bindable()) return cell;
        const adapter = try view.allocator.create(Adapter);
        adapter.* = .{
            .allocator = view.allocator,
            .io = view.shared.io,
            .random = view.shared.random,
            .env = view.shared.env,
            .names = policy.grants.env,
            .policy = policy,
            .tape = cell.tape,
        };
        if (private) {
            const permissions = policy.grants.permissions.?;
            adapter.files = .{ .view = policy.branch.? };
            adapter.workspace = .{
                .cwd = policy.grants.cwd,
                .read = permissions.read,
                .write = permissions.write,
            };
        }
        cell.adapter = adapter;
        cell.raw.?.setHost(adapter, Adapter.call);
        return cell;
    }

    pub fn deinit(cell: *Cell) void {
        if (cell.surrender()) |raw| {
            var owned = raw;
            owned.close();
        }
    }

    /// Deinits the cell and returns its engine cell, or null when it has none.
    /// The caller owns the result and closes or recycles it.
    fn surrender(cell: *Cell) ?backend.Cell {
        // Workers borrow the pending calls' strings, so the loop stops before they go.
        cell.drop();
        cell.clearCalls();
        cell.calls.deinit(cell.view.allocator);
        cell.removed.deinit(cell.view.allocator);
        cell.view.allocator.free(cell.run_id);
        cell.scratch.deinit();
        if (cell.tape != null or cell.scripts.capacity != 0 or cell.adapter != null)
            cell.releaseKept();
        const raw = cell.raw;
        cell.* = undefined;
        return raw;
    }

    /// The rest of `surrender` for a cell with a tape, scripts or an adapter. It stays out of
    /// line, so the path every recycled cell takes compiles small.
    noinline fn releaseKept(cell: *Cell) void {
        assert(cell.tape != null or cell.scripts.capacity != 0 or cell.adapter != null);
        if (cell.tape) |tape| {
            tape.arena.deinit();
            cell.view.allocator.destroy(tape);
        }
        for (cell.scripts.items) |s| s.destroy(cell);
        cell.scripts.deinit(cell.view.allocator);
        if (cell.adapter) |adapter| {
            if (adapter.kept) |kept| cell.view.allocator.free(kept);
            cell.view.allocator.destroy(adapter);
        }
    }

    /// The cell owns these slices until the next step or deinit. After a report error only
    /// deinit remains valid. Invalid JSON, unknown calls and wrong phases do not advance it.
    pub fn state(cell: *const Cell) State {
        var view = cell.current;
        if (view.status == .waiting or view.status == .paused) view.pending = cell.pendingCalls();
        if (cell.loop) |loop| {
            if (loop.machine.nodes.items.len > 1) view.pending = loop.pending.items;
        }
        return view;
    }

    /// The ABI owns one cursor per job. Only consecutive, single-realm stops share slots.
    pub const Cursor = struct { generation: u64, steps: u64, slots: u32, removed: u32 };

    /// A null removal list replaces all slots. Otherwise retire these zero-based slots and
    /// append `pending`. All slices borrow the cell until its next step.
    pub fn delta(cell: *Cell, cursor: *?Cursor, removed: *?[]const u32) State {
        const previous = cursor.*;
        cursor.* = null;
        removed.* = null;
        if (cell.current.status != .waiting and cell.current.status != .paused)
            return cell.state();
        if (cell.loop) |loop| if (loop.machine.nodes.items.len > 1) return cell.state();
        var view = cell.current;
        if (previous) |base| {
            if (cell.generation == base.generation and cell.steps - base.steps <= 1) {
                view.pending = cell.calls.items[base.slots..];
                removed.* = cell.removed.items[base.removed..];
            }
        }
        if (removed.* == null) {
            cell.compactCalls();
            view.pending = cell.calls.items;
        }
        cursor.* = .{
            .generation = cell.generation,
            .steps = cell.steps,
            .slots = @intCast(cell.calls.items.len),
            .removed = @intCast(cell.removed.items.len),
        };
        return view;
    }

    /// `now` moves a deterministic cell's clock before it reads the answer. Other cells ignore it.
    pub const Resolution = struct { id: u32, value: []const u8 = "null", now: ?f64 = null };
    pub const Rejection = struct { id: u32, message: []const u8, now: ?f64 = null };

    /// A journaled reply to a saved call. The first pass delivers these in slice order.
    pub const Delivery = union(enum) { resolve: Resolution, reject: Rejection };

    // Validate the whole suffix against the saved wait before any guest code or write.
    fn queue(cell: *Cell, replies: []const Delivery) Error!void {
        const pending = cell.state().pending;
        if (replies.len > pending.len) return error.UnknownCall;
        const loop = cell.loop.?;
        loop.begin();
        const arena = loop.arena.allocator();
        const owned = try arena.alloc(Delivery, replies.len);
        var seen: std.StaticBitSet(max_pending) = .empty;
        for (replies, owned) |reply, *copy| {
            const id = switch (reply) {
                inline else => |item| item.id,
            };
            const index = for (pending, 0..) |call, i| {
                if (call.id == id) break i;
            } else return error.UnknownCall;
            if (seen.isSet(index)) return error.UnknownCall;
            seen.set(index);
            switch (reply) {
                .resolve => |item| {
                    if (!try std.json.validate(arena, item.value)) return error.InvalidJson;
                    if (has_scripts) {
                        const target = loop.target(id);
                        if (target.node.cell.scriptAt(target.id)) |s|
                            try s.kind.validate(cell.view.allocator, item.value);
                    }
                    copy.* = .{ .resolve = .{
                        .id = id,
                        .value = try arena.dupe(u8, item.value),
                        .now = item.now,
                    } };
                },
                .reject => |item| {
                    if (!std.unicode.utf8ValidateSlice(item.message)) return error.InvalidJson;
                    copy.* = .{ .reject = .{
                        .id = id,
                        .message = try arena.dupe(u8, item.message),
                        .now = item.now,
                    } };
                },
            }
        }
        loop.replies = owned;
    }

    /// One settled call of a deterministic cell, named apart from the action result `Answer`.
    /// A rejection sets `message`, and `value` stays `null`. `now` is the clock the host passed
    /// with the answer. A synchronous tool call sets `sync`: its call has id 0 and the name
    /// `tool.action`, and a failure records the message `Tool failed`. A run of clock reads
    /// between two other answers sets `clock`, and its other fields keep their defaults.
    /// Node file calls use `fs.sync`. Crypto bytes draw from the seed.
    pub const Answered = struct {
        call: Call = .{ .id = 0, .tool = "", .input = "null" },
        value: []const u8 = "null",
        message: ?[]const u8 = null,
        now: ?f64 = null,
        /// A replay returns this reply to the guest's synchronous call without running the tool.
        sync: bool = false,
        /// The readings `Date` and `performance.now()` returned, in order. A replay returns
        /// them to the same reads, and a read at another point returns `error.Diverged`.
        clock: []const Reading = &.{},
    };

    /// Consecutive clock reads that returned one reading: whole milliseconds since the Unix
    /// epoch from the runtime's clock or the host's. A busy loop adds about one per millisecond.
    pub const Reading = struct { ms: f64, count: u32 };

    /// Answers that `Cell.takeAnswers` moved out of a cell, all in one arena.
    pub const Answers = struct {
        arena: Arena,
        items: []const Answered,

        pub fn deinit(answers: *Answers) void {
            answers.arena.deinit();
            answers.* = undefined;
        }
    };

    /// Settles one call with a JSON value. A timer needs only its id.
    pub fn resolve(cell: *Cell, answer: Resolution) Error!void {
        if (!try std.json.validate(cell.view.allocator, answer.value)) return error.InvalidJson;
        try cell.settle(answer.id, answer.value, false, answer.now);
    }

    /// Rejects one tool promise with a plain error message.
    pub fn reject(cell: *Cell, answer: Rejection) Error!void {
        if (!std.unicode.utf8ValidateSlice(answer.message)) return error.InvalidJson;
        const gpa = cell.view.allocator;
        const value = try std.json.Stringify.valueAlloc(gpa, answer.message, .{});
        defer gpa.free(value);
        try cell.settle(answer.id, value, true, answer.now);
    }

    /// Moves out the answers settled since the last take, oldest first, including the loop's
    /// and those a replay settled. Empty unless the cell is deterministic.
    pub fn takeAnswers(cell: *Cell) Answers {
        const gpa = cell.view.allocator;
        const tape = cell.tape orelse return .{ .arena = .init(gpa), .items = &.{} };
        const taken: Answers = .{ .arena = tape.arena, .items = tape.answers.items };
        tape.arena = .init(gpa);
        tape.answers = .empty;
        // The next read opens a new clock run, since the taken one belongs to the caller.
        tape.readings = .empty;
        assert(tape.answers.items.len == 0);
        return taken;
    }

    // Records the cell's answers from now on. The adapter shares the tape for synchronous calls,
    // and the engine reads the clock through it.
    fn record(cell: *Cell) Error!*Tape {
        assert(cell.tape == null);
        const gpa = cell.view.allocator;
        const tape = try gpa.create(Tape);
        const shared = cell.view.shared;
        tape.* = .{ .arena = .init(gpa), .clock = shared.clock, .io = shared.io };
        cell.tape = tape;
        if (cell.adapter) |adapter| adapter.tape = tape;
        if (cell.raw) |*raw| raw.setClock(Tape.read, tape);
        assert(cell.tape != null);
        return tape;
    }

    /// Each answer must settle the call the run makes at that point, or the run diverged. The
    /// guest's synchronous calls take sync answers from the tape during the steps.
    fn replay(cell: *Cell) Error!void {
        const tape = cell.tape.?;
        const answers = tape.replay;
        assert(answers.len != 0);
        defer tape.replay = &.{};
        if (tape.diverged) return error.Diverged;
        while (tape.cursor < answers.len) {
            // A slice can read the clock or call a sync tool, which moves the cursor.
            if (cell.current.status == .paused) {
                try cell.proceed();
                if (tape.diverged) return error.Diverged;
                continue;
            }
            const answer = answers[tape.cursor];
            if (answer.sync and std.mem.eql(u8, answer.call.tool, "js.leaf")) {
                try cell.replayLeaf(answer);
                continue;
            }
            if (has_scripts and answer.sync and std.mem.eql(u8, answer.call.tool, "script.start")) {
                if (cell.raw == null or cell.current.status != .waiting) return error.Diverged;
                const parent = std.json.parseFromSliceLeaky(Call, cell.scratch.allocator(), answer.call.input, .{}) catch return error.Diverged;
                const index = cell.find(parent.id) orelse return error.Diverged;
                const lang = Script.languageOf(cell.calls.items[index]) orelse return error.Diverged;
                try cell.enter(index, lang);
                continue;
            }
            // A sync answer or a clock run at the cursor while the run waits is a call or a read
            // the run never made.
            if (answer.sync or answer.clock.len != 0) return error.Diverged;
            if (cell.current.status != .waiting) return error.Diverged;
            const index = cell.find(answer.call.id) orelse return error.Diverged;
            if (!try sameCall(cell.view.allocator, cell.calls.items[index], answer.call))
                return error.Diverged;
            tape.cursor += 1;
            if (answer.message) |message| {
                try cell.reject(.{ .id = answer.call.id, .message = message, .now = answer.now });
            } else {
                try cell.resolve(.{ .id = answer.call.id, .value = answer.value, .now = answer.now });
            }
            if (tape.diverged) return error.Diverged;
        }
        // As after a thaw, the stop reports the pending list and the values the cell holds, not
        // the replayed effects. A store after the last answer is among the held values.
        cell.current.events = &.{};
        if (cell.current.status == .waiting and cell.raw != null) {
            if (!cell.raw.?.writeWaiting()) return error.InvalidReport;
            const held = try cell.readReport();
            const events = try cell.scratch.allocator().alloc(Event, held.stores.len);
            for (held.stores, events) |entry, *event| event.* = .{ .store = entry };
            cell.current.events = events;
        }
        assert(tape.cursor == answers.len);
    }

    fn newLeaf(cell: *Cell) error{Limit}!u32 {
        const id = cell.next_leaf;
        assert(id >= first_leaf);
        if (id >= leaf_end) return error.Limit;
        cell.next_leaf += 1;
        assert(cell.next_leaf <= leaf_end);
        return id;
    }

    // A completed child replays as one js.exec result. Reserve the IDs its leaves took
    // between sibling answers. Without that result only a checkpoint can resume the child.
    fn replayLeaf(cell: *Cell, answer: Answered) Error!void {
        const tape = cell.tape.?;
        const id = std.fmt.parseInt(u32, answer.call.input, 10) catch return error.Diverged;
        const index = cell.find(id) orelse return error.Diverged;
        if (!std.mem.eql(u8, cell.calls.items[index].tool, "js.exec")) return error.Diverged;
        if (answer.call.id != 0) return error.Diverged;
        for (tape.replay[tape.cursor + 1 ..]) |later| {
            if (later.call.id == id and !later.sync) break;
        } else return error.Diverged;
        _ = cell.newLeaf() catch return error.Diverged;
        try tape.keep(answer);
        tape.cursor += 1;
    }

    fn sameCall(gpa: std.mem.Allocator, call: Call, recorded: Call) Error!bool {
        if (call.timer_ms != null or recorded.timer_ms != null) return call.timer_ms == recorded.timer_ms;
        if (!std.mem.eql(u8, call.tool, recorded.tool)) return false;
        if (call.omitted != recorded.omitted) return false;
        return jsonEqual(gpa, call.input, recorded.input);
    }

    // Stored answers may have passed through another JSON writer, so compare values, not bytes.
    fn jsonEqual(gpa: std.mem.Allocator, a: []const u8, b: []const u8) Error!bool {
        if (std.mem.eql(u8, a, b)) return true;
        var arena: Arena = .init(gpa);
        defer arena.deinit();
        const left = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), a, .{}) catch
            return error.InvalidJson;
        const right = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), b, .{}) catch
            return error.InvalidJson;
        var x: Io.Writer.Allocating = .init(arena.allocator());
        var y: Io.Writer.Allocating = .init(arena.allocator());
        std.json.Stringify.value(left, .{}, &x.writer) catch return error.OutOfMemory;
        std.json.Stringify.value(right, .{}, &y.writer) catch return error.OutOfMemory;
        return std.mem.eql(u8, x.written(), y.written());
    }

    pub fn proceed(cell: *Cell) Error!void {
        try cell.view.check();
        if (cell.closed()) return error.Closed;
        if (cell.manual) try cell.view.owner(if (cell.recovering) &cell.loop.?.job else null);
        if (cell.raw == null) {
            if (!has_scripts or cell.current.status != .paused) return error.NotPaused;
            assert(cell.scripts.items.len == 1);
            return cell.runScript(cell.scripts.items[0]);
        }
        try cell.update(try cell.raw.?.proceed());
    }

    /// Writes only the backend snapshot. The caller owns and flushes the writer.
    pub fn snapshot(cell: *Cell, writer: *Io.Writer) Io.Writer.Error!void {
        if (cell.view.shared.closed.isSet()) return error.WriteFailed;
        if (cell.closed()) return error.WriteFailed;
        if (cell.busy()) return error.WriteFailed;
        if (cell.loop) |loop| if (loop.machine.nodes.items.len > 1) return error.WriteFailed;
        if (cell.current.status != .paused and cell.current.status != .waiting)
            return error.WriteFailed;
        if (cell.scripts.items.len != 0 or cell.raw == null) return error.WriteFailed;
        try cell.raw.?.snapshot(writer);
        try writeLocales(cell.view.shared, writer);
    }

    /// Copy the last clean wait, including the accumulated result and unread answers. The
    /// caller owns the bytes and frees them with the runtime allocator. Authenticate them
    /// with the run's identity before restore. The checksum detects damage, not substitution,
    /// and restore's checks refuse known forgeries without proving a forged heap sound.
    pub fn checkpoint(cell: *Cell) Error![]u8 {
        try cell.view.check();
        if (cell.closed()) return error.Closed;
        if (cell.raw) |raw| if (raw.session) return error.Unsupported;
        if (cell.hasLive()) return error.Unsupported;
        const loop = cell.loop orelse return error.NotPaused;
        if (cell.busy()) return error.Busy;
        // Answers a blocked cell holds settle only after its blocked call, outside any snapshot.
        if (cell.raw) |raw| if (raw.deferred.items.len != 0) return error.Busy;
        if (cell.current.status != .waiting or !loop.returned or loop.yielded != cell.settled)
            return error.NotPaused;
        const shared = cell.view.shared;
        shared.mutex.lockUncancelable(shared.io);
        defer shared.mutex.unlock(shared.io);
        if (shared.revision() != loop.revision) return error.StaleSnapshot;
        const binding = try Checkpoint.bind(cell.view, null);
        const workspace = try Checkpoint.capture(shared);
        defer shared.allocator.free(workspace);
        var data = Io.Writer.Allocating.init(shared.allocator);
        defer data.deinit();
        loop.machine.root().cell = cell;
        const count: u32 = @intCast(loop.machine.nodes.items.len);
        // A lone interpreter root replays its script and depends on no engine layout.
        const recorded: u64 = if (cell.raw != null or count > 1) fingerprint else 0;
        data.writer.writeAll(Checkpoint.magic) catch return error.OutOfMemory;
        data.writer.writeInt(u32, spec_version, .little) catch return error.OutOfMemory;
        data.writer.writeInt(u64, recorded, .little) catch return error.OutOfMemory;
        data.writer.writeInt(u32, count, .little) catch return error.OutOfMemory;
        for (loop.machine.nodes.items) |node| {
            const parent = if (node.parent) |p|
                std.mem.indexOfScalar(*Runtime.Machine.Node, loop.machine.nodes.items, p).?
            else
                0;
            assert(node.parent != null or cell.run_id.len != 0 or cell.unnamed);
            try saveFrame(node, @intCast(parent), binding, if (node.parent == null) workspace else "", &data);
        }
        const hash = Checkpoint.checksum(data.written());
        data.writer.writeAll(&hash) catch return error.OutOfMemory;
        return data.toOwnedSlice();
    }

    fn saveFrame(
        node: *Runtime.Machine.Node,
        parent: u32,
        binding: stores.Digest,
        workspace: []const u8,
        data: *Io.Writer.Allocating,
    ) Error!void {
        const cell = node.cell;
        const outcome = &node.outcome;
        const meter = &node.job.meter;
        const scripts = try cell.view.allocator.alloc(Script.Saved, cell.scripts.items.len);
        defer cell.view.allocator.free(scripts);
        for (cell.scripts.items, scripts) |s, *slot| slot.* = s.save();
        var pending: [max_pending]u32 = undefined;
        const calls = cell.pendingCalls();
        assert(calls.len <= pending.len);
        assert(cell.current.status == .waiting);
        for (calls, 0..) |call, i| pending[i] = call.id;
        const saved: Checkpoint = .{
            .parent = parent,
            .call = node.call,
            .loan = if (meter.tree) |tree| tree.fuel else null,
            .links = node.links.items,
            .pending = pending[0..calls.len],
            .scripts = scripts,
            .next_leaf = cell.next_leaf,
            .deterministic = cell.tape != null,
            .binding = binding,
            .workspace = workspace,
            .run = if (node.parent == null) cell.run_id else "",
            .memory = if (cell.raw) |raw| @intCast(raw.ceiling()) else 0,
            .timers = cell.timers,
            .settled = cell.settled,
            .calls = meter.calls,
            .bytes = meter.bytes,
            .remaining = meter.remaining,
            .output = outcome.items.items,
            .logs = outcome.lines.items,
            .stored = outcome.entries.items,
            .answers = if (cell.tape) |tape| tape.answers.items else &.{},
        };
        try saved.encode(cell, data);
    }

    fn closed(cell: *const Cell) bool {
        if (cell.poisoned) return true;
        const loop = cell.loop orelse return false;
        return loop.broken;
    }

    /// `auto` fires timers inside `next` and fails a cell that waits with nothing pending.
    /// `manual` leaves each timer in `pending` for the host and keeps such a cell waiting.
    pub const Timers = enum { auto, manual };

    /// Write the stable operation ID of the call `id` that `state` or `pass` lists, or that a
    /// call event names: the run's ID, the call number of each enclosing `js.exec` from the
    /// root, then the call's own number, joined by `/`. A replay with the same `id`, a restored
    /// checkpoint and a takeover write the same text.
    pub fn writeOperation(cell: *const Cell, w: *Io.Writer, id: u32) Io.Writer.Error!void {
        const loop = cell.loop orelse {
            // A raw snapshot's cell has no run until its first `next`.
            if (cell.run_id.len == 0) return;
            return w.print("{s}/{d}", .{ cell.run_id, id });
        };
        const to = loop.target(id);
        return Runtime.Machine.writeOperation(cell, w, to.node, to.id);
    }

    // A caller's ID names the run. Without one, 16 random hex digits keep two runs' operation
    // IDs apart, and a checkpoint keeps them.
    fn nameRun(cell: *Cell, id: ?[]const u8) Error!void {
        assert(cell.run_id.len == 0);
        const gpa = cell.view.allocator;
        if (id) |text| {
            if (!validRun(text)) return error.Unsupported;
            cell.run_id = try gpa.dupe(u8, text);
            cell.named();
            return;
        }
        var seed: [8]u8 = undefined;
        cell.view.shared.io.random(&seed);
        cell.run_id = try gpa.dupe(u8, &std.fmt.bytesToHex(seed, .lower));
        assert(cell.run_id.len == 16);
        cell.named();
    }

    // The adapter scopes the IDs of Node file changes by the run's ID, which the cell owns.
    fn named(cell: *Cell) void {
        const adapter = cell.adapter orelse return;
        adapter.run_id = cell.run_id;
        assert(adapter.run_id.len == cell.run_id.len);
    }

    // A caller's run ID holds no `/`, which separates the call numbers of an operation ID.
    // Otherwise run `turn/2` and the second call of run `turn` would issue the same IDs.
    fn validRun(id: []const u8) bool {
        return journal.valid(id) and std.mem.findScalar(u8, id, '/') == null;
    }

    // A run an action starts takes the action's operation ID and a number, which may hold `/`.
    fn nameNested(cell: *Cell, id: []const u8) Error!void {
        assert(cell.run_id.len == 0);
        assert(id.len != 0);
        if (!journal.valid(id)) return error.Unsupported;
        cell.run_id = try cell.view.allocator.dupe(u8, id);
        cell.named();
    }

    pub const NextError = Error || Io.Cancelable || error{Unanswered};

    /// Run the runtime's tools and timers until every pending call is the host's, then return
    /// the state, or null once the cell ends. No supplied call runs between returns, so a
    /// snapshot after `next` holds none. The host settles at least one call before the next
    /// `next`, or it returns `error.Unanswered`. The events gather every report since the last
    /// return. The cell owns them until the next `next` or deinit.
    pub fn next(cell: *Cell) NextError!?State {
        const loop = try cell.start();
        const m = &loop.machine;
        // A failed pass can leave supplied calls half done, so the cell closes with it.
        errdefer {
            loop.broken = true;
            loop.driver.workers.cancel(loop.driver.io);
        }
        while (true) {
            try loop.driver.io.checkCancel();
            const progress = try cell.advance();
            try loop.driver.launch(m);
            switch (progress) {
                .done => return null,
                .slice => {},
                .waiting => try loop.driver.wait(m),
                .idle => return cell.pass(),
            }
        }
    }

    /// One step of `next` for a host that runs the work itself. After each step it runs
    /// `work()` and settles each token with `settleWork`. At `idle`, `pass` returns the state
    /// `next` would return, and at `done`, `result` returns the outcome.
    pub fn advance(cell: *Cell) NextError!Progress {
        const loop = try cell.start();
        if (loop.broken) return error.Closed;
        if (loop.done) return .done;
        try cell.view.owner(if (cell.recovering) &loop.job else null);
        errdefer loop.broken = true;
        const replies = loop.replies;
        loop.replies = &.{};
        for (replies) |reply| switch (reply) {
            .resolve => |item| try cell.resolve(item),
            .reject => |item| try cell.reject(item),
        };
        if (cell.recovering) for (loop.machine.nodes.items) |node| {
            if (node.seen != node.cell.steps) {
                cell.recovering = false;
                break;
            }
        };
        loop.begin();
        const progress = try loop.machine.step();
        switch (progress) {
            .done => loop.done = true,
            .idle => {
                // Only the host's calls remain. Each pass needs at least one answer.
                if (loop.yielded == cell.settled) return error.Unanswered;
                try loop.expose(false);
                try loop.list(cell.state().pending);
                loop.yielded = cell.settled;
                const shared = cell.view.shared;
                shared.mutex.lockUncancelable(shared.io);
                defer shared.mutex.unlock(shared.io);
                loop.revision = shared.revision();
                loop.returned = true;
            },
            .waiting, .slice => {},
        }
        return progress;
    }

    /// The work reported since the last `take`, including hops a settle started.
    pub fn work(cell: *const Cell) []const Runtime.Work {
        const loop = cell.loop orelse return &.{};
        return loop.machine.work.items;
    }

    /// Whether the host holds a work token of this cell that it has not settled. A snapshot
    /// then would miss that call's answer.
    pub fn busy(cell: *const Cell) bool {
        const loop = cell.loop orelse return false;
        return loop.replies.len != 0 or loop.machine.waiting();
    }

    /// Mark the reported work as taken.
    pub fn take(cell: *Cell) void {
        if (cell.loop) |loop| loop.machine.work.clearRetainingCapacity();
    }

    /// Settle one token of `work`. An unknown or settled token changes nothing.
    pub fn settleWork(cell: *Cell, token: u64, reply: WorkReply) NextError!void {
        const loop = cell.loop orelse return error.UnknownCall;
        if (loop.broken) return error.Closed;
        loop.machine.root().cell = cell;
        errdefer loop.broken = true;
        try loop.machine.settle(token, reply);
    }

    /// The state of a pass that returned `idle`, with every event since the last pass. The cell
    /// owns it until the next pass or deinit.
    pub fn pass(cell: *const Cell) State {
        var view = cell.state();
        if (cell.loop) |loop| {
            view.events = loop.events.items;
            if (loop.listed) |listed| view.pending = listed;
        }
        return view;
    }

    /// The outcome once `next` returns null, as `exec` returns it. The caller owns the run.
    /// Call it once. Before the loop ends, or a second time, it returns `error.NotPaused`.
    pub fn result(cell: *Cell, diagnostics: ?*Diagnostics) ExecError!Run {
        const loop = cell.loop orelse return error.NotPaused;
        if (loop.broken) return error.Closed;
        if (!loop.done or loop.taken) return error.NotPaused;
        loop.taken = true;
        return loop.machine.take().finish(diagnostics);
    }

    /// Write the outcome once `advance` returns `done`, as a guest's `js.exec` reads it. Call
    /// it once instead of `result`.
    pub fn writeResult(cell: *Cell, out: *Io.Writer) ExecError!void {
        const loop = cell.loop orelse return error.NotPaused;
        if (loop.broken) return error.Closed;
        if (!loop.done or loop.taken) return error.NotPaused;
        loop.taken = true;
        var outcome = loop.machine.take();
        defer outcome.deinit();
        outcome.write(out) catch return error.OutOfMemory;
    }

    fn start(cell: *Cell) Error!*Loop {
        if (cell.poisoned) return error.Closed;
        if (cell.loop) |loop| {
            // A restored cell moves to its caller after the loop recovers its result.
            loop.machine.root().cell = cell;
            return loop;
        }
        try cell.view.check();
        const gpa = cell.view.allocator;
        const shared = cell.view.shared;
        const loop = try gpa.create(Loop);
        errdefer gpa.destroy(loop);
        loop.* = .{
            .job = .{ .shared = shared, .policy = cell.view.policy },
            .machine = undefined,
            .driver = undefined,
            .arena = .init(gpa),
            .timers = cell.timers,
        };
        loop.job.meter.limits = cell.view.policy.grants.limits;
        loop.driver = Driver.init(gpa, shared.io, &loop.wake);
        errdefer loop.driver.deinit();
        loop.machine = try Runtime.Machine.init(shared, &loop.job, cell);
        loop.machine.loop = loop;
        loop.job.attach(&loop.wake);
        cell.loop = loop;
        assert(cell.steps != 0);
        return loop;
    }

    // Only a cell with a loop does work here, so it stays out of line from `surrender`, which
    // every recycled cell runs.
    fn drop(cell: *Cell) void {
        if (cell.loop != null) cell.dropLoop();
    }

    noinline fn dropLoop(cell: *Cell) void {
        const loop = cell.loop.?;
        const gpa = cell.view.allocator;
        // The machine clears the root cell's job, and the cell may have moved since the last step.
        loop.machine.root().cell = cell;
        loop.driver.deinit();
        loop.machine.deinit();
        loop.pending.deinit(gpa);
        loop.job.detach();
        if (loop.job.meter.tree) |tree| tree.release();
        loop.arena.deinit();
        gpa.destroy(loop);
        cell.loop = null;
    }

    // The loop never lends the cell's budget, since a lending cell cannot snapshot. A nested
    // run takes its own budget from the runtime's limits, as a direct host call does.
    const Loop = struct {
        job: Runtime.Job,
        machine: Runtime.Machine,
        driver: Driver,
        wake: Io.Event = .unset,
        /// Set after a pass returns, so the next pass starts with no events.
        returned: bool = true,
        /// Copies of the events since the last return.
        arena: Arena,
        events: std.ArrayList(Event) = .empty,
        replies: []const Delivery = &.{},
        pending: std.ArrayList(Call) = .empty,
        /// The pending calls of the last idle pass with their operation IDs, in the arena.
        listed: ?[]const Call = null,
        timers: Timers,
        yielded: ?u64 = null,
        revision: ?u64 = null,
        done: bool = false,
        taken: bool = false,
        /// Set when a pass fails. Only deinit remains valid.
        broken: bool = false,

        fn begin(loop: *Loop) void {
            if (!loop.returned) return;
            _ = loop.arena.reset(.retain_capacity);
            loop.events = .empty;
            loop.listed = null;
            loop.returned = false;
        }

        const Target = struct { node: *Runtime.Machine.Node, id: u32 };

        fn target(loop: *Loop, id: u32) Target {
            for (loop.machine.nodes.items[1..]) |node| {
                for (node.links.items) |link| {
                    if (link.id == id) return .{ .node = node, .id = link.local };
                }
            }
            return .{ .node = loop.machine.root(), .id = id };
        }

        // A child keeps its ID across sibling waits. Restore must find the saved mapping.
        fn childId(root: *Cell, to: Target, restoring: bool) Error!u32 {
            const node = to.node;
            assert(node.parent != null);
            for (node.links.items) |link| {
                if (link.local != to.id) continue;
                if (link.id < first_leaf or link.id >= root.next_leaf) return error.InvalidSnapshot;
                return link.id;
            }
            if (restoring) return error.InvalidSnapshot;
            const id = try root.newLeaf();
            if (root.tape) |tape| {
                // Replay sees only the outermost js.exec, even for a grandchild's call.
                var child = node;
                while (child.parent.?.parent != null) child = child.parent.?;
                var buf: [10]u8 = undefined;
                const input = std.fmt.bufPrint(&buf, "{d}", .{child.call}) catch unreachable;
                try tape.keep(.{ .sync = true, .call = .{
                    .id = 0,
                    .tool = "js.leaf",
                    .input = input,
                } });
            }
            try node.links.append(root.view.allocator, .{ .local = to.id, .id = id });
            return id;
        }

        // Publish only leaves. A nested call hides the parent that waits for it.
        fn expose(loop: *Loop, restoring: bool) Error!void {
            const m = &loop.machine;
            const root = m.root().cell;
            const gpa = root.view.allocator;
            loop.pending.clearRetainingCapacity();
            if (m.nodes.items.len == 1) return;
            for (m.nodes.items) |node| {
                var count: u32 = 0;
                for (node.cell.pendingCalls()) |call| {
                    if (m.flying(node, call.id)) continue;
                    var leaf = call;
                    if (node.parent != null) {
                        count += 1;
                        leaf.id = try childId(root, .{ .node = node, .id = call.id }, restoring);
                        for (loop.pending.items) |other| {
                            if (other.id == leaf.id) return error.InvalidSnapshot;
                        }
                    }
                    if (loop.pending.items.len == max_pending) return error.Limit;
                    try loop.pending.append(gpa, leaf);
                }
                if (restoring and node.links.items.len != count) return error.InvalidSnapshot;
            }
        }

        // Each pending tool call carries the operation ID of its node and local call.
        fn list(loop: *Loop, pending: []const Call) Error!void {
            const arena = loop.arena.allocator();
            const listed = try arena.dupe(Call, pending);
            for (listed) |*call| {
                if (call.timer_ms != null) continue;
                var out = Io.Writer.Allocating.init(arena);
                loop.rootCell().writeOperation(&out.writer, call.id) catch return error.OutOfMemory;
                call.operation_id = out.written();
            }
            loop.listed = listed;
        }

        fn rootCell(loop: *Loop) *Cell {
            return loop.machine.root().cell;
        }

        // A reply can clear other timers or finish an entire subtree. Drop every borrowed
        // call whose owner went away before another host can inspect the state.
        fn prune(loop: *Loop) void {
            for (loop.machine.nodes.items[1..]) |node| {
                var i = node.links.items.len;
                while (i > 0) {
                    i -= 1;
                    if (node.cell.find(node.links.items[i].local) == null) _ = node.links.orderedRemove(i);
                }
            }
            var i = loop.pending.items.len;
            while (i > 0) {
                i -= 1;
                const to = loop.target(loop.pending.items[i].id);
                if (to.node.cell.find(to.id) == null) _ = loop.pending.orderedRemove(i);
            }
        }

        fn collect(loop: *Loop, node: *Runtime.Machine.Node) Error!bool {
            assert(node.parent != null);
            const events = node.cell.current.events;
            defer node.cell.current.events = &.{};
            for (events) |event| {
                if (event == .message) {
                    const gpa = loop.arena.allocator();
                    try loop.events.append(gpa, try copy(gpa, event));
                } else if (!try node.outcome.take(event, node.job)) {
                    node.job.stop = .{ .limited = .output_bytes };
                    return false;
                }
            }
            return true;
        }

        fn gather(loop: *Loop, outcome: *Outcome, job: *Runtime.Job, events: []const Event) Error!bool {
            const scratch = loop.arena.allocator();
            for (events) |event| {
                var copied = try copy(scratch, event);
                if (copied == .call and copied.call.timer_ms == null)
                    copied.call.operation_id = try loop.machine.operation(scratch, loop.machine.root(), copied.call.id);
                // Only a raw restore's unnamed run issues calls with an empty operation ID.
                if (copied == .call and copied.call.timer_ms == null and copied.call.operation_id.len == 0)
                    assert(loop.machine.root().cell.unnamed);
                try loop.events.append(scratch, copied);
                // A manual cell's messages reach its host and charge nothing.
                if (event == .message) continue;
                if (!try outcome.take(event, job)) {
                    job.stop = .{ .limited = .output_bytes };
                    return false;
                }
            }
            assert(loop.events.items.len >= events.len);
            return true;
        }

        fn copy(gpa: Allocator, event: Event) Error!Event {
            return switch (event) {
                .call => |call| .{ .call = .{
                    .id = call.id,
                    .tool = try gpa.dupe(u8, call.tool),
                    .input = try gpa.dupe(u8, call.input),
                    .omitted = call.omitted,
                    .timer_ms = call.timer_ms,
                } },
                .output => |item| .{ .output = try Outcome.copy(gpa, item) },
                .store => |entry| .{ .store = .{
                    .key = try gpa.dupe(u8, entry.key),
                    .value = try gpa.dupe(u8, entry.value),
                } },
                .message => |message| .{ .message = .{
                    .name = try gpa.dupe(u8, message.name),
                    .data = try gpa.dupe(u8, message.data),
                } },
                .log => |line| .{ .log = .{ .level = line.level, .text = try gpa.dupe(u8, line.text) } },
                .notice => |text| .{ .notice = try gpa.dupe(u8, text) },
                .cleared, .yield => event,
            };
        }
    };

    /// Why an `exec` script that the loop stopped has no streams.
    pub fn refusal(cell: *const Cell) Runtime.Admission {
        const stop = (cell.loop orelse return error.Unsupported).job.stop orelse
            return error.Unsupported;
        return switch (stop) {
            .limited => error.Limit,
            .cancelled => error.Closed,
            else => error.Unsupported,
        };
    }

    /// Whether a script of the cell keeps its interpreter, which no checkpoint can hold.
    fn hasLive(cell: *const Cell) bool {
        for (cell.scripts.items) |s| if (s.live != null) return true;
        return false;
    }

    fn scriptAt(cell: *const Cell, id: u32) ?*Script {
        for (cell.scripts.items) |s| if (s.leaf.id == id) return s;
        return null;
    }

    fn settle(cell: *Cell, id: u32, value: []const u8, failed: bool, now: ?f64) Error!void {
        const loop = cell.loop orelse return cell.local(id, value, failed, now);
        if (loop.broken) return error.Closed;
        if (loop.replies.len != 0) return error.Busy;
        const m = &loop.machine;
        m.root().cell = cell;
        const to = loop.target(id);
        if (m.flying(to.node, to.id)) return error.UnknownCall;
        defer loop.prune();
        if (to.node.parent == null) return cell.local(id, value, failed, now);
        return cell.settleChild(to, value, failed, now);
    }

    /// The rest of `settle` for a call of a child cell. It stays out of line, so the root's
    /// path compiles small.
    noinline fn settleChild(
        cell: *Cell,
        to: Loop.Target,
        value: []const u8,
        failed: bool,
        now: ?f64,
    ) Error!void {
        const loop = cell.loop.?;
        const m = &loop.machine;
        assert(to.node.parent != null);
        if (cell.current.status != .waiting) return error.UnknownCall;
        try cell.view.owner(if (cell.recovering) &loop.job else null);
        const child = to.node.cell;
        const before = child.settled;
        child.local(to.id, value, failed, now) catch |err| {
            if (child.settled != before or child.poisoned) loop.broken = true;
            return err;
        };
        errdefer loop.broken = true;
        cell.settled += 1;
        loop.begin();
        // Publish completed children in delivery order, before a later sibling can win
        // the same Promise.race. No new host work starts until the next pass.
        var node = to.node;
        while (node.parent) |parent| {
            if (try loop.collect(node) and switch (node.cell.current.status) {
                .waiting, .paused => true,
                else => false,
            }) break;
            try m.end(node);
            if (cell.recovering) cell.markRevision();
            try m.sweep();
            node = parent;
        }
        if (cell.recovering) cell.markRevision();
    }

    fn markRevision(cell: *Cell) void {
        const shared = cell.view.shared;
        shared.mutex.lockUncancelable(shared.io);
        defer shared.mutex.unlock(shared.io);
        cell.loop.?.job.recovery_revision = shared.revision();
    }

    fn local(cell: *Cell, id: u32, value: []const u8, failed: bool, now: ?f64) Error!void {
        try cell.view.check();
        if (cell.closed()) return error.Closed;
        if (cell.current.status != .waiting) return error.UnknownCall;
        const index = cell.find(id) orelse return error.UnknownCall;
        const plain = !cell.manual and !cell.recovering and cell.tape == null and
            !(has_scripts and cell.scriptAt(id) != null);
        const reply: Reply = .{ .value = value, .failed = failed, .now = now };
        if (!plain) return cell.localKept(index, id, reply);
        if (now) |time| if (cell.raw) |*raw| raw.advance(time);
        const status = try cell.raw.?.resolve(id, value, failed);
        try cell.consume(index);
        try cell.update(status);
    }

    /// The rest of `local` for a cell that keeps a tape, recovers, runs scripts or has a manual
    /// owner. It stays out of line, so the plain path compiles small.
    noinline fn localKept(cell: *Cell, index: u32, id: u32, reply: Reply) Error!void {
        const value = reply.value;
        const failed = reply.failed;
        const now = reply.now;
        assert(cell.calls.items[index].id == id);
        if (cell.manual) try cell.view.owner(if (cell.recovering) &cell.loop.?.job else null);
        const before = cell.settled;
        defer if (cell.recovering and cell.settled != before) cell.markRevision();
        // The answer is copied before the engine reads it, so a failed copy settles nothing. It
        // enters the tape before the step, whose synchronous calls follow it.
        const at = if (cell.tape) |tape| tape.answers.items.len else 0;
        if (cell.tape) |tape| try keepReply(tape, cell.calls.items[index], reply);
        errdefer if (cell.tape) |tape| {
            if (cell.settled == before) _ = tape.answers.orderedRemove(at);
        };
        if (has_scripts) if (cell.scriptAt(id)) |s| {
            if (!failed) try s.kind.validate(cell.view.allocator, value);
            const answer: script.Reply = .{ .value = value, .failed = failed };
            if (s.live) |running| try running.reply(answer) else try s.observe(s.kind, s.leaf, answer);
            try cell.consume(index);
            if (now) |time| if (cell.raw) |*raw| raw.advance(time);
            return cell.runScript(s);
        };
        if (now) |time| if (cell.raw) |*raw| raw.advance(time);
        const status = try cell.raw.?.resolve(id, value, failed);
        try cell.consume(index);
        try cell.update(status);
    }

    // Two replies can land before the next pass. Keep the earlier report before the new
    // one replaces its scratch space. The driver still queues calls from the pending list.
    fn consume(cell: *Cell, index: u32) Error!void {
        cell.settled += 1;
        errdefer cell.poisoned = true;
        if (cell.loop) |loop| {
            const root = loop.machine.root();
            if (root.seen != cell.steps and cell.current.events.len != 0) {
                loop.begin();
                if (!try loop.gather(&root.outcome, root.job, cell.current.events))
                    return error.ReportLimit;
            }
        }
        cell.remove(index);
    }

    const Reply = struct { value: []const u8, failed: bool, now: ?f64 };

    fn keepReply(tape: *Tape, call: Call, reply: Reply) Error!void {
        var kept: Answered = .{ .call = call, .now = reply.now };
        if (reply.failed) {
            // The caller frees `reply.value`, so the message never borrows it.
            kept.message = std.json.parseFromSliceLeaky([]const u8, tape.arena.allocator(), reply.value, .{
                .allocate = .alloc_always,
            }) catch return error.InvalidJson;
        } else kept.value = reply.value;
        try tape.keep(kept);
    }

    fn find(cell: *const Cell, id: u32) ?u32 {
        const slots = cell.calls.items;
        if (slots.len == 0) return null;
        // The VM numbers requests in issue order. Dense batches index directly even
        // after arbitrary retirements. A compacted range can have gaps between IDs.
        if (cell.reordered) {
            // A checkpoint or a child script can interleave leaf IDs with VM IDs.
            for (slots, 0..) |call, i| {
                if (call.id == id and call.input.len != 0) return @intCast(i);
            }
            return null;
        }
        if (id < slots[0].id or id > slots[slots.len - 1].id) return null;
        var lo: u32 = 0;
        var hi: u32 = @intCast(slots.len);
        var at = @min(id - slots[0].id, hi - 1);
        while (lo < hi) {
            const call = slots[at];
            if (call.id == id) return if (call.input.len == 0) null else at;
            if (call.id < id) lo = at + 1 else hi = at;
            at = lo + (hi - lo) / 2;
        }
        return null;
    }

    fn callCount(cell: *const Cell) u32 {
        return @intCast(cell.calls.items.len - cell.removed.items.len);
    }

    // Only a full read needs a contiguous slice. Its space follows the slots so the
    // infallible state accessor never allocates and does not renumber a delta's slots.
    fn pendingCalls(cell: *const Cell) []const Call {
        const items = cell.calls.items;
        if (cell.removed.items.len == 0) return items;
        const view = items.ptr[items.len..cell.calls.capacity];
        assert(view.len >= cell.callCount());
        var count: u32 = 0;
        for (items) |call| {
            if (call.input.len == 0) continue;
            view[count] = call;
            count += 1;
        }
        assert(count == cell.callCount());
        return view[0..count];
    }

    fn clearCalls(cell: *Cell) void {
        for (cell.calls.items) |call| {
            if (call.input.len == 0) continue;
            cell.view.allocator.free(call.tool);
            cell.view.allocator.free(call.input);
        }
        cell.calls.clearRetainingCapacity();
        cell.reordered = false;
        cell.removed.clearRetainingCapacity();
        cell.generation += 1;
    }

    fn compactCalls(cell: *Cell) void {
        if (cell.removed.items.len == 0) return;
        const ordered = cell.pendingCalls();
        @memcpy(cell.calls.items[0..ordered.len], ordered);
        cell.calls.items.len = ordered.len;
        if (ordered.len < 2) cell.reordered = false;
        cell.removed.clearRetainingCapacity();
        cell.generation += 1;
    }

    fn remove(cell: *Cell, index: u32) void {
        assert(index < cell.calls.items.len);
        const call = &cell.calls.items[index];
        assert(call.input.len != 0);
        cell.view.allocator.free(call.tool);
        cell.view.allocator.free(call.input);
        // Every live input is JSON, including a timer's decimal delay.
        call.input = "";
        cell.removed.appendAssumeCapacity(index);
        assert(cell.removed.items.len <= cell.calls.items.len);
    }

    // Workers borrow these strings until settlement, even across intervening reports.
    fn remember(cell: *Cell, call: Call) error{ InvalidJson, OutOfMemory }!void {
        const gpa = cell.view.allocator;
        if (call.input.len == 0 or cell.find(call.id) != null) return error.InvalidJson;
        // Retired slots wait for the next new call, so a drain keeps every report a delta.
        // Compacting here keeps the slots within twice the live calls, plus one.
        if (cell.removed.items.len != 0 and cell.removed.items.len >= cell.callCount()) cell.compactCalls();
        assert(cell.removed.items.len <= cell.calls.items.len);
        const slots = cell.calls.items.len + 1;
        try cell.calls.ensureTotalCapacity(gpa, 2 * slots);
        try cell.removed.ensureTotalCapacity(gpa, slots);
        const name = try gpa.dupe(u8, call.tool);
        errdefer gpa.free(name);
        const input = try gpa.dupe(u8, call.input);
        errdefer gpa.free(input);
        if (cell.calls.getLastOrNull()) |last| {
            if (call.id <= last.id) cell.reordered = true;
        }
        cell.calls.appendAssumeCapacity(.{
            .id = call.id,
            .tool = name,
            .input = input,
            .omitted = call.omitted,
            .timer_ms = call.timer_ms,
        });
    }

    fn update(cell: *Cell, stop: backend.State) Error!void {
        // Once the VM consumes an answer, a failed report cannot leave the old wait live.
        errdefer {
            cell.poisoned = true;
            cell.current = .{ .status = .failed };
        }
        if (cell.adapter) |adapter| if (adapter.failure) |err| return err;
        if (cell.tape) |tape| if (tape.lost) return error.OutOfMemory;
        _ = cell.scratch.reset(.retain_capacity);
        cell.steps += 1;
        cell.current = .{ .status = switch (stop) {
            .waiting => .waiting,
            .paused => .paused,
            .done => .ok,
            .failed => .failed,
        } };
        // A pause leaves the previous report in the backend buffer.
        if (stop == .paused) return;
        const report = try cell.readReport();
        cell.current.events = try report.events(cell.scratch.allocator());
        if (report.@"error") |text| cell.current.@"error" = .from(text);
        if (stop == .done) cell.current.value = report.value;
        // The engine records a hard stop apart from the guest's exception text.
        if (stop == .failed and cell.raw.?.limit != .none) {
            cell.current.status = .limited;
            cell.current.limit = if (cell.raw.?.limit == .fuel) .fuel else .memory_bytes;
            cell.current.@"error" = null;
        }
        assert(cell.current.status != .limited or cell.current.limit != null);
        if (stop != .waiting) return;

        if (cell.recover_pending) {
            // The VM cannot enumerate waiters in the middle of an instruction.
            if (!cell.raw.?.writeWaiting()) return error.InvalidReport;
            const waiting = try cell.readReport();
            for (waiting.calls) |call| try cell.remember(try call.decode());
            cell.recover_pending = false;
            if (cell.restored) try cell.recoverStores(waiting.stores, report.stores);
        } else {
            for (report.cleared) |id| {
                if (cell.find(id)) |i| {
                    if (cell.calls.items[i].timer_ms == null) return error.InvalidReport;
                    cell.remove(i);
                }
            }
            for (report.calls) |call| {
                if (call.timer and std.mem.indexOfScalar(u32, report.cleared, call.id) != null)
                    continue;
                try cell.remember(try call.decode());
            }
        }
        // A host that owns time, or a restored cell's host, decides how long an idle cell waits.
        if (cell.callCount() == 0 and cell.timers == .auto and !cell.restored) {
            cell.current.status = .failed;
            cell.current.@"error" = .{ .message = "The cell waits without a pending call." };
        }
    }

    // Puts the values a restored cell stored before its snapshot ahead of this report's events.
    // A key the report writes again keeps only the report's later events.
    fn recoverStores(cell: *Cell, stored: []const Stored, written: []const Stored) Error!void {
        assert(cell.restored);
        const scratch = cell.scratch.allocator();
        var events: std.ArrayList(Event) = .empty;
        try events.ensureTotalCapacity(scratch, stored.len + cell.current.events.len);
        outer: for (stored) |entry| {
            for (written) |later| if (std.mem.eql(u8, later.key, entry.key)) continue :outer;
            events.appendAssumeCapacity(.{ .store = entry });
        }
        events.appendSliceAssumeCapacity(cell.current.events);
        assert(events.items.len >= cell.current.events.len);
        cell.current.events = events.items;
    }

    fn readReport(cell: *Cell) Error!Report {
        const bytes = cell.raw.?.report();
        if (bytes.len > cell.view.config.max_report_bytes) return error.ReportLimit;
        // A single call batch or store copies its fields once, without decoding the envelope
        // the backend just wrote. A snapshot can move heap strings before the next step.
        const root = @import("root");
        if (!@hasDecl(root, "reuse_modules") or root.reuse_modules) if (cell.raw.?.simple) |one| {
            const scratch = cell.scratch.allocator();
            if (one.id) |id| {
                const calls = try scratch.alloc(Report.Request, @max(1, one.pairs.len / 2));
                const name = try scratch.dupe(u8, one.key);
                for (calls, 0..) |*call, i| call.* = .{
                    .id = id + @as(u32, @intCast(i)),
                    .tool = name,
                    .input = try scratch.dupe(u8, one.input(&cell.raw.?, @intCast(i))),
                };
                return .{ .calls = calls };
            }
            if (one.text.len == 0) return .{};
            const writes = try scratch.alloc(Stored, 1);
            writes[0] = .{
                .key = try scratch.dupe(u8, one.key),
                .value = try scratch.dupe(u8, one.text),
            };
            return .{ .stores = writes };
        };
        return std.json.parseFromSliceLeaky(Report, cell.scratch.allocator(), bytes, .{
            .allocate = .alloc_always,
        }) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidReport,
        };
    }
};

const Report = struct {
    calls: []const Request = &.{},
    output: []const Item = &.{},
    stores: []const Stored = &.{},
    cleared: []const u32 = &.{},
    messages: []const Message = &.{},
    logs: []const Log = &.{},
    notices: []const []const u8 = &.{},
    yield: bool = false,
    order: ?[]const u8 = null,
    /// JSON text of a finished run's value.
    value: ?[]const u8 = null,
    @"error": ?[]const u8 = null,

    const Request = struct {
        id: u32,
        tool: []const u8,
        input: []const u8,
        omitted: bool = false,
        timer: bool = false,

        fn decode(request: Request) Error!Call {
            var call: Call = .{
                .id = request.id,
                .tool = request.tool,
                .input = request.input,
                .omitted = request.omitted,
            };
            if (request.timer) {
                call.timer_ms = std.fmt.parseInt(u32, request.input, 10) catch
                    return error.TimerLimit;
            }
            return call;
        }
    };

    const Item = struct {
        type: enum { text, image, audio },
        text: ?[]const u8 = null,
        image_url: ?[]const u8 = null,
        audio_url: ?[]const u8 = null,
        detail: ?[]const u8 = null,

        fn decode(item: Item) Error!Output {
            return switch (item.type) {
                .text => .{ .text = item.text orelse return error.InvalidReport },
                .image => .{ .image = .{
                    .data_url = item.image_url orelse return error.InvalidReport,
                    .detail = item.detail orelse return error.InvalidReport,
                } },
                .audio => .{ .audio = .{
                    .data_url = item.audio_url orelse return error.InvalidReport,
                } },
            };
        }
    };

    fn events(report: Report, gpa: Allocator) Error![]const Event {
        const lengths = [_]u32{
            @intCast(report.calls.len),   @intCast(report.output.len),   @intCast(report.stores.len),
            @intCast(report.cleared.len), @intCast(report.messages.len), @intCast(report.logs.len),
            @intCast(report.notices.len),
            if (report.order) |order|
                @intCast(std.mem.countScalar(u8, order, 'y'))
            else
                @intFromBool(report.yield),
        };
        const tags = "costmlny";
        var total: u32 = 0;
        for (lengths) |length| total += length;
        const order = pick: {
            if (report.order) |given| {
                if (report.@"error" == null) break :pick given;
                // A hard stop can land between the prelude's push to a list and its push to
                // the order, so a failed run's order can disagree with its lists. Its events
                // then follow the grouped order.
                var counted: u32 = 0;
                for (lengths, tags) |length, tag| {
                    if (std.mem.countScalar(u8, given, tag) == length) counted += length;
                }
                if (counted == total and given.len == total) break :pick given;
            }
            const grouped = try gpa.alloc(u8, total);
            var offset: u32 = 0;
            for (lengths, tags) |length, tag| {
                @memset(grouped[offset..][0..length], tag);
                offset += length;
            }
            assert(offset == total);
            break :pick grouped;
        };
        if (order.len != total) return error.InvalidReport;
        const items = try gpa.alloc(Event, total);
        var positions: [tags.len]u32 = @splat(0);
        for (order, items) |tag, *item| {
            const k = std.mem.indexOfScalar(u8, tags, tag) orelse return error.InvalidReport;
            const i = positions[k];
            if (i >= lengths[k]) return error.InvalidReport;
            positions[k] += 1;
            item.* = switch (tag) {
                'c' => .{ .call = try report.calls[i].decode() },
                'o' => .{ .output = try report.output[i].decode() },
                's' => .{ .store = report.stores[i] },
                't' => .{ .cleared = report.cleared[i] },
                'm' => .{ .message = report.messages[i] },
                'l' => .{ .log = report.logs[i] },
                'n' => .{ .notice = report.notices[i] },
                'y' => .yield,
                else => unreachable,
            };
        }
        return items;
    }
};

/// A tool returns JSON or a plain rejection message. The host keeps the bytes alive until
/// `run` returns, or borrows the call's input, which stays valid through settlement.
pub const Answer = union(enum) { value: []const u8, message: []const u8 };

/// An action borrows its input and capability slices until return. Its view and descendants
/// expire at return. Copy the handle, not a pointer to the callback's stack.
pub const Invocation = struct {
    runtime: Runtime.View,
    id: u32,
    name: []const u8,
    input: []const u8,
    omitted: bool,
    /// The stable operation ID, as on `Call.operation_id`. A direct host `invoke` carries the
    /// ID its caller passed, and a handler's own `invoke` extends its caller's ID.
    operation_id: []const u8 = "",
    /// Scratch memory for this call, such as a parsed input. Free it before return.
    allocator: Allocator,
};

/// Give an action a typed input. `std.json` parses the guest's argument into `Input` before
/// `run` sees it, and a mismatch answers `Invalid input: ` and the parse error's name. The
/// parsed value lives until `run` returns. Pass the result as `Action.run`.
pub fn action(
    comptime Input: type,
    comptime run: fn (?*anyopaque, Io, Invocation, Input) Io.Cancelable!Answer,
) *const fn (?*anyopaque, Io, Invocation) Io.Cancelable!Answer {
    return struct {
        fn parsed(context: ?*anyopaque, io: Io, call: Invocation) Io.Cancelable!Answer {
            const options: std.json.ParseOptions = .{ .allocate = .alloc_always };
            const text = call.input;
            const input = std.json.parseFromSlice(Input, call.allocator, text, options) catch |err|
                return switch (err) {
                    inline else => |e| .{ .message = "Invalid input: " ++ @errorName(e) },
                };
            defer input.deinit();
            return run(context, io, call, input.value);
        }
    }.parsed;
}

pub const Host = struct {
    context: ?*anyopaque = null,
    /// An explicit empty host disables automatic tool dispatch.
    actions: bool = false,
    /// Each event arrives once, one at a time. Event slices last through this call. A guest
    /// child's forwarded messages can arrive from the worker thread that runs the child.
    on_event: ?*const fn (?*anyopaque, Event) Io.Cancelable!void = null,
};

// A run's end before exec splits it into a `Run` or an error with diagnostics.
// Owns output and this turn's writes until `deinit` or `finish`. The last write wins.
const Outcome = struct {
    ending: Ending = .ok,
    output: []const Output = &.{},
    logs: []const Log = &.{},
    stored: []const Stored = &.{},
    value: ?[]const u8 = null,
    arena: Arena,
    items: std.ArrayList(Output) = .empty,
    lines: std.ArrayList(Log) = .empty,
    entries: std.ArrayList(Stored) = .empty,
    keys: std.StringHashMapUnmanaged(u32) = .empty,

    const Ending = union(enum) {
        ok,
        failed: Failure,
        denied: []const u8,
        limited: Limit,
        cancelled,
    };

    fn stopped(gpa: Allocator, ending: Ending) Outcome {
        assert(ending != .ok);
        assert(ending != .denied);
        return .{ .ending = ending, .arena = .init(gpa) };
    }

    fn deinit(outcome: *Outcome) void {
        outcome.arena.deinit();
        outcome.* = undefined;
    }

    fn copy(gpa: Allocator, item: Output) Error!Output {
        return switch (item) {
            .text => |text| .{ .text = try gpa.dupe(u8, text) },
            .image => |image| .{ .image = .{
                .data_url = try gpa.dupe(u8, image.data_url),
                .detail = try gpa.dupe(u8, image.detail),
            } },
            .audio => |audio| .{ .audio = .{ .data_url = try gpa.dupe(u8, audio.data_url) } },
        };
    }

    // Charge an event to the output budget, then keep its output, log line or write.
    // False when the budget refuses it.
    fn take(outcome: *Outcome, event: Event, run: *Runtime.Job) Error!bool {
        const amount = event.charge();
        if (amount != 0 and !run.output(amount)) return false;
        const gpa = outcome.arena.allocator();
        switch (event) {
            .output => |item| try outcome.items.append(gpa, try copy(gpa, item)),
            .log => |line| try outcome.lines.append(gpa, .{
                .level = line.level,
                .text = try gpa.dupe(u8, line.text),
            }),
            .store => |entry| try outcome.store(entry),
            .call, .cleared, .message, .notice, .yield => {},
        }
        assert(amount != 0 or event == .call or event == .store or event == .cleared or event == .yield);
        return true;
    }

    // A finished run's value shares the output budget, as the report's other payloads do.
    fn keep(outcome: *Outcome, state: State, run: *Runtime.Job) Error!void {
        if (run.stop != null or state.status != .ok) return;
        const value = state.value orelse return;
        assert(value.len != 0);
        if (!run.output(value.len)) {
            run.stop = .{ .limited = .output_bytes };
            return;
        }
        outcome.value = try outcome.arena.allocator().dupe(u8, value);
    }

    fn store(outcome: *Outcome, entry: Stored) Error!void {
        const gpa = outcome.arena.allocator();
        const value = try gpa.dupe(u8, entry.value);
        const slot = try outcome.keys.getOrPut(gpa, entry.key);
        if (slot.found_existing) {
            assert(slot.value_ptr.* < outcome.entries.items.len);
            outcome.entries.items[slot.value_ptr.*].value = value;
            return;
        }
        slot.key_ptr.* = try gpa.dupe(u8, entry.key);
        slot.value_ptr.* = @intCast(outcome.entries.items.len);
        try outcome.entries.append(gpa, .{ .key = slot.key_ptr.*, .value = value });
        assert(outcome.keys.count() == outcome.entries.items.len);
    }

    // A driver stop wins over the cell's own stop. Copy borrowed text into the arena.
    fn end(outcome: *Outcome, state: State, stop: ?Ending) Error!void {
        const gpa = outcome.arena.allocator();
        outcome.output = outcome.items.items;
        outcome.logs = outcome.lines.items;
        outcome.stored = outcome.entries.items;
        outcome.ending = if (stop) |early| switch (early) {
            .denied => |name| .{ .denied = try gpa.dupe(u8, name) },
            else => early,
        } else switch (state.status) {
            .ok => .ok,
            .limited => .{ .limited = state.limit.? },
            .failed => failed: {
                const failure = state.@"error" orelse Failure{ .message = "The cell failed." };
                const text = failure.stack orelse failure.message;
                break :failed .{ .failed = .from(try gpa.dupe(u8, text)) };
            },
            .paused, .waiting => unreachable,
        };
        if (outcome.ending != .ok) outcome.value = null;
        if (outcome.ending == .cancelled) {
            outcome.output = &.{};
            outcome.logs = &.{};
            outcome.stored = &.{};
        }
        assert(outcome.output.len <= outcome.items.items.len);
        assert(outcome.stored.len <= outcome.entries.items.len);
    }

    // Consume the outcome. Only a stop with diagnostics copies its details out.
    fn finish(outcome: Outcome, diagnostics: ?*Diagnostics) ExecError!Run {
        if (outcome.ending == .ok) return .{
            .output = outcome.output,
            .logs = outcome.logs,
            .stored = outcome.stored,
            .value = outcome.value,
            .arena = outcome.arena,
        };
        var owned = outcome;
        defer owned.arena.deinit();
        assert(owned.ending != .ok);
        assert(owned.ending != .cancelled or owned.output.len == 0);
        if (diagnostics) |diag| try diag.fill(&owned);
        return switch (owned.ending) {
            .ok => unreachable,
            .failed => error.Failed,
            .denied => error.Denied,
            .limited => error.Limited,
            .cancelled => error.Canceled,
        };
    }

    // The reply a guest parent reads from `js.exec`, with JavaScript's spelling.
    fn write(outcome: Outcome, out: *Io.Writer) Io.Writer.Error!void {
        assert(outcome.ending != .cancelled or outcome.output.len == 0);
        assert(outcome.ending != .cancelled or outcome.stored.len == 0);
        try out.print("{{\"status\":\"{s}\",", .{@tagName(outcome.ending)});
        switch (outcome.ending) {
            .ok, .cancelled => {},
            .failed => |failure| {
                try out.print("\"error\":{{\"message\":{f}", .{std.json.fmt(failure.message, .{})});
                if (failure.stack) |stack|
                    try out.print(",\"stack\":{f}", .{std.json.fmt(stack, .{})});
                try out.writeAll("},");
            },
            .denied => |name| try out.print("\"tool\":{f},", .{std.json.fmt(name, .{})}),
            .limited => |limit| try out.print("\"limit\":\"{s}\",", .{switch (limit) {
                .memory_bytes => "memoryBytes",
                .output_bytes => "outputBytes",
                .fuel, .operations => @tagName(limit),
            }}),
        }
        try out.writeAll("\"output\":[");
        for (outcome.output, 0..) |item, i| {
            if (i != 0) try out.writeByte(',');
            switch (item) {
                .text => |text| try std.json.Stringify.value(.{
                    .type = "text",
                    .text = text,
                }, .{}, out),
                .image => |image| try std.json.Stringify.value(.{
                    .type = "image",
                    .dataUrl = image.data_url,
                    .detail = image.detail,
                }, .{}, out),
                .audio => |audio| try std.json.Stringify.value(.{
                    .type = "audio",
                    .dataUrl = audio.data_url,
                }, .{}, out),
            }
        }
        try out.writeAll("],\"logs\":[");
        for (outcome.logs, 0..) |line, i| {
            if (i != 0) try out.writeByte(',');
            try std.json.Stringify.value(.{ .level = @tagName(line.level), .text = line.text }, .{}, out);
        }
        try out.writeAll("],\"stored\":{");
        for (outcome.stored, 0..) |entry, i| {
            if (i != 0) try out.writeByte(',');
            try out.print("{f}:{s}", .{ std.json.fmt(entry.key, .{}), entry.value });
        }
        try out.writeByte('}');
        if (outcome.value) |value| try out.print(",\"value\":{s}", .{value});
        try out.writeByte('}');
    }
};

// Runs a machine's work on `Io`: actions and hops on workers, timers on one deadline wait.
// Only the control thread touches the machine, so workers publish each reply on a queue.
const Driver = struct {
    gpa: Allocator,
    io: Io,
    workers: Io.Group = .init,
    /// The run's wake event, which close and revocation also set.
    wake: *Io.Event,
    answers: Io.Queue(Completion),
    buffer: []Completion,
    timers: std.ArrayList(Timer) = .empty,

    const Machine = Runtime.Machine;
    const Timer = struct { token: u64, deadline: Io.Clock.Timestamp };
    const Completion = struct { token: u64, reply: Io.Cancelable!WorkReply };

    fn init(gpa: Allocator, io: Io, wake: *Io.Event) Driver {
        return .{ .gpa = gpa, .io = io, .wake = wake, .answers = .init(&.{}), .buffer = &.{} };
    }

    fn deinit(driver: *Driver) void {
        driver.workers.cancel(driver.io);
        var pending: [1]Completion = undefined;
        while ((driver.answers.getUncancelable(driver.io, &pending, 0) catch unreachable) != 0) {
            const reply = pending[0].reply catch continue;
            if (reply != .fetched or reply.fetched != .response) continue;
            driver.gpa.free(reply.fetched.response.body);
            driver.gpa.free(reply.fetched.response.location);
        }
        driver.gpa.free(driver.buffer);
        driver.timers.deinit(driver.gpa);
    }

    /// Step until the root ends.
    fn run(driver: *Driver, m: *Machine) (Error || Io.Cancelable)!void {
        while (true) {
            try driver.io.checkCancel();
            const status = try m.step();
            try driver.launch(m);
            switch (status) {
                .done => return,
                .slice => {},
                .waiting, .idle => try driver.wait(m),
            }
        }
    }

    // Start each work item once. Inline fallback could block the control thread on its own
    // cancellation, so workers must run concurrently.
    fn launch(driver: *Driver, m: *Machine) (Error || Io.Cancelable)!void {
        defer m.work.clearRetainingCapacity();
        // A host-driven wait needs no worker queue. Allocate once before any worker can
        // publish, and never move its buffer while a worker can hold it.
        if (driver.buffer.len == 0 and m.work.items.len != 0) {
            driver.buffer = try driver.gpa.alloc(Completion, max_pending);
            driver.answers = .init(driver.buffer);
        }
        for (m.work.items) |item| switch (item.kind) {
            .timer => |delay| try driver.timers.append(driver.gpa, .{
                .token = item.token,
                .deadline = .fromNow(driver.io, .{ .clock = .awake, .raw = .fromMilliseconds(delay) }),
            }),
            // A native backend answers at once, so a load waits on nothing.
            .load => try driver.timers.append(driver.gpa, .{
                .token = item.token,
                .deadline = .fromNow(driver.io, .{ .clock = .awake, .raw = .fromMilliseconds(0) }),
            }),
            .tool => |call| driver.workers.concurrent(driver.io, runTool, .{
                driver,
                item.token,
                call.action,
                call.invocation,
            }) catch return error.Limit,
            .fetch => |url| driver.workers.concurrent(driver.io, runFetch, .{
                driver,
                item.token,
                m.shared.network.?,
                url,
            }) catch return error.Limit,
        };
    }

    fn runTool(driver: *Driver, token: u64, handler: Runtime.Action, call: Invocation) Io.Cancelable!void {
        const answer = handler.run(handler.context, driver.io, call);
        driver.publish(token, if (answer) |value| .{ .answer = value } else |err| err);
    }

    fn runFetch(driver: *Driver, token: u64, transport: Runtime.Network, url: []const u8) Io.Cancelable!void {
        const reply = transport.send(transport.context, driver.io, .{ .url = url, .allocator = driver.gpa });
        driver.publish(token, if (reply) |value| .{ .fetched = value } else |err| err);
    }

    fn publish(driver: *Driver, token: u64, reply: Io.Cancelable!WorkReply) void {
        driver.answers.putOneUncancelable(driver.io, .{ .token = token, .reply = reply }) catch
            unreachable;
        driver.wake.set(driver.io);
    }

    // Settle one reply or the earliest live timer, whichever comes first, or return on close.
    fn wait(driver: *Driver, m: *Machine) (Error || Io.Cancelable)!void {
        var i: u32 = 0;
        while (i < driver.timers.items.len) {
            const item = driver.timers.items[i];
            if (m.live(item.token)) {
                i += 1;
                continue;
            }
            _ = driver.timers.orderedRemove(i);
            try m.settle(item.token, .fired);
        }
        var next: ?u32 = null;
        for (driver.timers.items, 0..) |item, at| {
            if (next == null or item.deadline.compare(.lt, driver.timers.items[next.?].deadline))
                next = @intCast(at);
        }
        const timeout: Io.Timeout = if (next) |at|
            .{ .deadline = driver.timers.items[at].deadline }
        else
            .none;
        const policy = m.root().job.policy;
        while (true) {
            // Reset before reading the queue. A worker that races the read sets it again.
            driver.wake.reset();
            if (policy.closed()) return;
            var ready: [1]Completion = undefined;
            const n = driver.answers.get(driver.io, &ready, 0) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Closed => unreachable,
            };
            if (n != 0) return m.settle(ready[0].token, try ready[0].reply);
            driver.wake.waitTimeout(driver.io, timeout) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Timeout => {
                    const fired = driver.timers.orderedRemove(next.?);
                    return m.settle(fired.token, .fired);
                },
            };
        }
    }
};

/// Build setup images from trusted setup scripts and check them before a runtime runs one.
pub const images = @import("image.zig");

/// Locale sets a native host names instead of supplying files.
pub const locales = struct {
    /// Every locale this native build embeds, all 59 files of `src/intl/data`, sorted by tag,
    /// for `JavaScriptOptions.locales`. Create borrows them in place and skips the per-file
    /// SHA-256, since each header's sum is checked at build time. Snapshots bind each tag and
    /// SHA-256 as supplying the same files by hand does, so a snapshot moves between this
    /// runtime and a Wasm runtime given those files. A build without Intl holds only each
    /// file's header, which binds alike. Wasm builds embed English alone, so naming this
    /// there fails to compile, and a Wasm host supplies the files.
    pub const builtin: []const Runtime.Locale = if (is_wasm)
        @compileError("Wasm builds embed English alone: supply locale files instead")
    else
        &builtin_list;
};

// A distinct `Runtime.Locale` keeps the wire parser's instance shared, so the list converts.
const builtin_list = blk: {
    var list: [backend.builtin_locales.len]Runtime.Locale = undefined;
    for (backend.builtin_locales, &list) |file, *entry| entry.* = .{ .tag = file.tag, .bytes = file.bytes };
    break :blk list;
};

/// Configure JavaScript cells and sessions.
pub fn javascript(options: Runtime.JavaScriptOptions) Runtime.Tool {
    return .{ .js = options };
}

/// Register named actions. The machine copies names and borrows callback contexts.
pub fn tool(options: Runtime.Custom) Runtime.Tool {
    return .{ .custom = options };
}

/// Let guests reach the hosts in `permissions.net` through `options.send`: JavaScript's
/// `fetch`, the shell's `curl` and Python's `urllib.request`. The runtime checks each hop,
/// including every redirect, before the transport sees it. `fetch` needs a web or Node image. A host grant without this tool fails with `error.Unsupported`.
pub fn network(options: Runtime.Network) Runtime.Tool {
    return .{ .net = options };
}

/// Give guests `search`, which ranks the custom tool actions of a run's view for a query, as
/// OpenCode's Code Mode searches its catalog. A harness can declare a few tools to its model
/// and let scripts find the rest. A custom tool named `search` beside it fails with
/// `error.Unsupported`, since the guest name `tools.search` would mean both.
pub fn search() Runtime.Tool {
    return .search;
}

/// Install the /work tree without an interpreter. A backend replaces the private tree.
pub fn fs(options: Runtime.Filesystem) Runtime.Tool {
    return .{ .fs = options };
}

/// Install the shell and its utilities. A script reaches files with `fs` in its view, runs
/// `python3` with Python installed, calls a custom tool by its name, as `market.price ACME`, and
/// fetches with `curl` under a network tool. A runtime with a store refuses it with `error.Unsupported`.
pub fn sh() Runtime.Tool {
    return .sh;
}

/// Install Python. A source reaches files with `fs` in its view, through the same volume the
/// host, JavaScript and the shell use, calls a custom tool as `tools.market.price("ACME")`, and
/// fetches with `urllib.request` under a network tool. A core built without Python, and a runtime with a
/// store, refuse it with `error.Unsupported`.
pub fn python() Runtime.Tool {
    return .py;
}

/// A machine owns its tools. Only the owner can create sessions and restore snapshots.
/// Close requests cancellation. Await active calls before deinit, which invalidates all borrows.
pub const Runtime = struct {
    owner: *Shared,
    id: ?[]const u8,
    js: *const JavaScript,
    fs: Files,
    sh: Shell,
    py: Python,
    /// The network receipts of named runs on a stored runtime (specs/core/007-takeover).
    net: Net,
    capabilities: Capabilities,

    /// The store IDs whose heads the owners check before each call: the machine's, then each
    /// overlay's. A host whose store answers only between core calls feeds them first. The
    /// slices live in `arena`.
    pub fn heads(self: *const Runtime, arena: Allocator) Allocator.Error![]const []const u8 {
        const shared = self.owner;
        shared.mutex.lockUncancelable(shared.io);
        defer shared.mutex.unlock(shared.io);
        const machine = shared.stored orelse return &.{};
        var list: std.ArrayList([]const u8) = .empty;
        try list.append(arena, try arena.dupe(u8, machine.id));
        for (shared.overlays.items) |item| {
            const owner = item.stored orelse continue;
            try list.append(arena, try arena.dupe(u8, owner.id));
        }
        assert(list.items.len <= 1 + shared.overlays.items.len);
        return list.items;
    }

    const Names = []const []const u8;

    /// Only the owner holds receipts. A scoped view or a guest can neither list nor settle one.
    pub const Net = struct {
        owner: *Shared,

        /// A provider's reply, as `reconcile` takes it.
        pub const Reply = journal.Outcome;
        /// A hop whose reply an earlier owner lost.
        pub const Uncertain = journal.Uncertain;

        /// Lists the hops whose reply an owner lost before a takeover fenced it. The slices
        /// live in `arena`. Fails with `Unsupported` without a store and a network tool.
        pub fn uncertain(self: Net, arena: Allocator) Admission![]const Uncertain {
            const shared = self.owner;
            shared.mutex.lockUncancelable(shared.io);
            defer shared.mutex.unlock(shared.io);
            const owner = try self.stored();
            const list = try journal.uncertain(owner, arena);
            assert(list.len <= journal.ceiling);
            return list;
        }

        /// Settles the uncertain hop `id` from evidence outside the runtime: the provider's
        /// reply, or null when the request never reached it, so the next run may send it.
        /// Never settles a hop this owner claimed, since it may still finish (`Denied`).
        pub fn reconcile(self: Net, id: []const u8, reply: ?Reply) Admission!void {
            const shared = self.owner;
            shared.mutex.lockUncancelable(shared.io);
            defer shared.mutex.unlock(shared.io);
            const owner = try self.stored();
            var scratch: Arena = .init(shared.allocator);
            defer scratch.deinit();
            try journal.reconcile(owner, scratch.allocator(), id, reply);
        }

        /// Reads every receipt into a store that answers only between core calls, so a named
        /// run's steps find them (`journal.prefetch`). Returns `Gap` while the store lacks a
        /// block the walk can reach. Without a store or a network tool nothing reads them.
        pub fn prefetch(self: Net) Admission!void {
            const shared = self.owner;
            shared.mutex.lockUncancelable(shared.io);
            defer shared.mutex.unlock(shared.io);
            if (shared.closed.isSet()) return error.Closed;
            if (shared.network == null) return;
            const owner = shared.stored orelse return;
            var scratch: Arena = .init(shared.allocator);
            defer scratch.deinit();
            try journal.prefetch(owner, scratch.allocator());
        }

        fn stored(self: Net) Admission!*stores.Owner {
            const shared = self.owner;
            if (shared.closed.isSet()) return error.Closed;
            if (shared.network == null) return error.Unsupported;
            return shared.stored orelse error.Unsupported;
        }
    };
    pub const Store = stores.Store;
    const Admission = Error || volume.storage.Error;
    const Shared = struct {
        allocator: Allocator,
        arena: Arena,
        io: Io,
        custom: []const Custom = &.{},
        /// The only path from guest `fetch` to the network.
        network: ?Network = null,
        /// Whether guests call `search` (`sdk.search()`).
        search: bool = false,
        typescript: bool,
        js: JavaScript,
        has_js: bool,
        tree: ?volume.Volume = null,
        /// The copy-on-write overlay of each read-only backend, by the guest path it shows at,
        /// in the arena. Each overlay keeps its edits on the heap.
        overlays: std.ArrayList(Overlaid) = .empty,
        /// Each live mount by its guest path, in the arena.
        lives: std.ArrayList(Lived) = .empty,
        stored: ?*stores.Owner = null,
        env: []const Variable = &.{},
        clock: ?Clock = null,
        random: ?Random = null,
        /// The setup image every cell restores, owned by the arena, or empty.
        image: []const u8 = &.{},
        /// The locales every cell serves, sorted by tag, their bytes owned by the arena or
        /// borrowed from `locales.builtin`.
        locales: backend.Locales = .{},
        /// Why the last restore refused its snapshot's locales, such as `locale fr extra`.
        refusal: [refusal_bytes]u8 = undefined,
        refusal_len: u8 = 0,
        /// The machine that stamps file versions and store heads, drawn on first use, so a
        /// runtime that never reads it never loads the host's entropy.
        identity: ?[16]u8 = null,
        mutex: Io.Mutex = .init,
        closed: Io.Event = .unset,
        /// Revocations and closes waiting on `mutex`. A script's slices step aside for them,
        /// since the mutex does not queue its waiters and a script retakes it at once.
        stopping: std.atomic.Value(u32) = .init(0),
        active: std.DoublyLinkedList = .{},
        pending: u32 = 0,
        slots: [max_pending]?*Branch = @splat(null),
        /// The last work token any run of this runtime issued (006-host-abi H3).
        tokens: u64 = 0,

        const Lived = struct { path: []const u8, live: live.Live, state: live.State = .{} };

        const Overlaid = struct {
            path: []const u8,
            overlay: *volume.overlay.Overlay,
            initial: u32,
            /// The store's owner of the overlay's edits, under the runtime id and the path.
            stored: ?*stores.Owner = null,
        };

        // Each revision advances monotonically. Even all 64 mounts at their u32 limit fit.
        fn revision(self: *const Shared) ?u64 {
            var total: u64 = if (self.tree) |*tree| tree.revision else return null;
            for (self.overlays.items) |item| total += item.overlay.upper.revision - item.initial;
            return total;
        }

        // A store that answers only between core calls refuses each head it lacks with `Gap`.
        // The open loads every head it reads before it changes anything: the machine's, the
        // legacy journal's and each overlay's. One refusal then names them all, and a retry
        // finds no proposal of the refused open.
        fn preload(self: *Shared, store: *stores.Store, id: []const u8) Admission!void {
            var scratch: Arena = .init(self.allocator);
            defer scratch.deinit();
            const arena = scratch.allocator();
            var names: std.ArrayList([]const u8) = .empty;
            try names.append(arena, id);
            try names.append(arena, try journal.legacyName(arena, id));
            for (self.overlays.items) |item| {
                try names.append(arena, try arena.print("{s}\x1fmount:{s}", .{ id, item.path }));
            }
            assert(names.items.len == 2 + self.overlays.items.len);
            var gap = false;
            for (names.items) |name| {
                if (!store.lock.tryLock()) return error.Storage;
                defer store.lock.unlock();
                _ = store.vtable.load(store.context, arena, name) catch |err| switch (err) {
                    error.Gap => {
                        gap = true;
                        continue;
                    },
                    else => return err,
                };
            }
            if (gap) return error.Gap;
        }

        pub fn machine(self: *Shared) [16]u8 {
            if (self.identity) |identity| return identity;
            var identity: [16]u8 = undefined;
            self.io.random(&identity);
            self.identity = identity;
            assert(self.identity != null);
            return identity;
        }

        // Each overlay keeps its edits under its own head, the runtime id, a unit separator and the
        // mount path, so a restore finds them again. Every overlay restores before any publishes:
        // a store that answers between core calls refuses a missing block with `Gap`, and a
        // claim published before that refusal would reach the store from an open that failed.
        fn storeOverlays(
            self: *Shared,
            store: *stores.Store,
            id: []const u8,
            claim: bool,
        ) Admission!void {
            for (self.overlays.items) |*item| {
                var name_buf: [512 + volume.max_path]u8 = undefined;
                const head = .{ id, item.path };
                const name = std.fmt.bufPrint(&name_buf, "{s}\x1fmount:{s}", head) catch
                    return error.Limit;
                const upper = &item.overlay.upper;
                const open = stores.Owner.open;
                const gpa = self.allocator;
                const opened = open(gpa, store, name, self.machine(), .{}, upper, claim);
                item.stored = opened catch |err| switch (err) {
                    // A mount that a stored runtime did not have starts empty.
                    error.NotFound => if (claim)
                        try open(gpa, store, name, self.machine(), .{}, upper, false)
                    else
                        return err,
                    else => return err,
                };
                assert(item.stored != null);
            }
            for (self.overlays.items) |*item| {
                try item.stored.?.publish();
                assert(item.stored.?.image.pending == 0);
                item.overlay.commit = .{ .context = item.stored.?, .apply = commitOverlay, .replace = replaceOverlay };
            }
        }

        fn commitOverlay(
            context: *anyopaque,
            upper: *volume.Volume,
            r: volume.Request,
        ) volume.storage.Error!volume.Reply {
            const owner: *stores.Owner = @ptrCast(@alignCast(context));
            return owner.apply(upper, .{}, r, null);
        }

        // One head swap publishes a staged volume, as a rename does after its edits. Its last
        // edit records the root and revision it replaces and the apply's digest, so a
        // checkpoint bound to the old root can resume after this one apply (Checkpoint.landed).
        fn replaceOverlay(
            context: *anyopaque,
            upper: *volume.Volume,
            note: *const stores.Digest,
        ) volume.storage.Error!void {
            const owner: *stores.Owner = @ptrCast(@alignCast(context));
            try owner.current();
            var counted: [4]u8 = undefined;
            std.mem.writeInt(u32, &counted, owner.image.revision, .little);
            const record: [Checkpoint.landed_bytes]u8 = owner.image.root ++ counted ++ note.*;
            const path = volume.overlay.applied_path;
            _ = try upper.apply(.{}, .{ .op = .upsert, .path = path, .a = &record });
            assert(volume.overlay.Overlay.landed(upper) != null);
            try owner.image.create(upper);
            try owner.publish();
        }

        // A backend without `write` shows through an overlay that keeps the edits.
        fn writable(
            self: *Shared,
            path: []const u8,
            lower: volume.Backend,
        ) Admission!volume.Backend {
            if (lower.write != null) return lower;
            const arena = self.arena.allocator();
            try self.overlays.ensureUnusedCapacity(arena, 1);
            const overlay = try arena.create(volume.overlay.Overlay);
            const made = volume.overlay.Overlay.init(self.allocator, lower);
            overlay.* = made catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.Storage,
            };
            const name = try arena.dupe(u8, path);
            self.overlays.appendAssumeCapacity(.{
                .path = name,
                .overlay = overlay,
                .initial = overlay.upper.revision,
            });
            return overlay.backend();
        }

        fn dropOverlays(self: *Shared) void {
            for (self.overlays.items) |item| {
                if (item.stored) |owner| owner.deinit();
                item.overlay.deinit();
            }
            self.overlays.clearRetainingCapacity();
        }

        // The same lock orders file commits, handler admission and revocation.
        fn acquire(self: *Shared, policy: *const Policy) error{ Closed, Limit }!void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (policy.closedLocked()) return error.Closed;
            if (self.pending == max_pending) return error.Limit;
            self.pending += 1;
            assert(self.pending <= max_pending);
        }

        // The engine reads through one context, so these readers find each source here.
        fn sources(self: *Shared) ?backend.Sources {
            if (self.clock == null and self.random == null) return null;
            return .{
                .context = self,
                .wall = if (self.clock != null) wall else null,
                .monotonic = if (self.clock != null) monotonic else null,
                .number = if (self.random != null) number else null,
            };
        }

        // File times read the runtime's clock, so a replay with the same clock repeats them.
        fn fileTime(self: *Shared) i64 {
            if (self.clock) |clock| return volume.nanoseconds(clock.wall(clock.context));
            const now: i64 = @intCast(Io.Clock.real.now(self.io).nanoseconds);
            assert(now > 0);
            return now;
        }

        // Python reads the runtime's clock and random source, as JavaScript does, and the
        // host's clock and entropy without them.
        fn pythonClock(context: *anyopaque, which: sdk_python.Clock) i64 {
            const self: *Shared = @ptrCast(@alignCast(context));
            if (self.clock) |clock| {
                const ms = if (which == .realtime) clock.wall(clock.context) else clock.monotonic(clock.context);
                return if (std.math.isFinite(ms) and ms >= 0) @intFromFloat(ms * std.time.ns_per_ms) else 0;
            }
            const io_clock: Io.Clock = switch (which) {
                .realtime => .real,
                .monotonic => .awake,
                .process => .cpu_process,
                .thread => .cpu_thread,
            };
            const ns: i64 = @intCast(io_clock.now(self.io).nanoseconds);
            assert(ns >= 0);
            return ns;
        }

        fn pythonEntropy(context: *anyopaque, out: []u8) bool {
            const self: *Shared = @ptrCast(@alignCast(context));
            if (self.random) |random| return random.bytes(random.context, out);
            self.io.random(out);
            return true;
        }

        fn wall(context: ?*anyopaque) callconv(.c) f64 {
            const self: *Shared = @ptrCast(@alignCast(context.?));
            const clock = self.clock.?;
            return clock.wall(clock.context);
        }

        fn monotonic(context: ?*anyopaque) callconv(.c) f64 {
            const self: *Shared = @ptrCast(@alignCast(context.?));
            const clock = self.clock.?;
            return clock.monotonic(clock.context);
        }

        fn number(context: ?*anyopaque) callconv(.c) f64 {
            const self: *Shared = @ptrCast(@alignCast(context.?));
            const random = self.random.?;
            if (random.number) |read| return read(random.context);
            // The engine reads NaN as 0. 53 bits split as the TypeScript and Rust SDKs split them.
            var buf: [8]u8 = undefined;
            if (!random.bytes(random.context, &buf)) return std.math.nan(f64);
            const high = std.mem.readInt(u32, buf[0..4], .little) >> 5;
            const low = std.mem.readInt(u32, buf[4..8], .little) >> 6;
            const sum = @as(f64, @floatFromInt(high)) * 67108864.0 + @as(f64, @floatFromInt(low));
            return sum / 9007199254740992.0;
        }

        fn release(self: *Shared) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            assert(self.pending > 0);
            self.pending -= 1;
        }

        // Waits while a revocation or close waits on `mutex`. The caller holds no lock.
        fn letStop(self: *Shared) void {
            if (comptime is_wasm) return;
            while (self.stopping.load(.acquire) != 0) std.Thread.yield() catch {};
        }

        fn wakeClosed(self: *Shared) void {
            var node = self.active.first;
            while (node) |n| : (node = n.next) {
                const run: *Job = @alignCast(@fieldParentPtr("node", n));
                assert(run.shared == self);
                if (run.policy.closedLocked()) run.wake.set(self.io);
            }
        }

        /// Whether the runtime answers the tool `name` of a script on `p` itself. A script
        /// reaches files, commands and interpreters without `tools`, so those are not tools.
        fn answers(self: *Shared, p: *const Policy, name: []const u8) bool {
            var job: Job = .{ .shared = self, .policy = p };
            const route = job.action(.{ .id = 0, .tool = name, .input = "null" }) orelse
                return false;
            return switch (route) {
                .custom, .net, .search => true,
                .files, .load, .exec, .script => false,
            };
        }

        /// Whether a script of `p` can call a tool the runtime answers, and so can wait.
        fn reaches(self: *const Shared, p: *const Policy) bool {
            const names = p.grants.tools;
            if (self.network != null and contains(names, "net")) return true;
            if (self.search and contains(names, "search")) return true;
            for (self.custom) |spec| if (contains(names, spec.name)) return true;
            return false;
        }

        /// True when a script of `p` can wait on a lazy file. Only read-only mounts wait,
        /// since a writable backend would publish effects outside the journal. The caller
        /// holds the lock.
        fn lazy(self: *const Shared, p: *const Policy) bool {
            if (!p.files) return false;
            const tree = &(self.tree orelse return false);
            if (!tree.private or self.overlays.items.len == 0) return false;
            return tree.mounts.items.len == self.overlays.items.len;
        }
    };

    pub const Tool = union(enum) {
        js: JavaScriptOptions,
        fs: Filesystem,
        sh,
        py,
        net: Network,
        search,
        custom: Custom,
    };
    /// One transport that sends a checked hop and never follows a redirect itself.
    pub const Network = struct {
        context: ?*anyopaque = null,
        /// Can run concurrently with other hops and must honor cancellation through `Io`.
        send: *const fn (?*anyopaque, Io, Hop) Io.Cancelable!Reply,

        pub const Hop = struct {
            /// An absolute `https` URL on a granted host.
            url: []const u8,
            /// Allocates `Response.location` and `Response.body`. The runtime frees both.
            allocator: Allocator,
            /// A longer body rejects the request with `Limit`, so stop reading past it.
            max_body: u32 = net.max_body,
        };
        /// A message rejects the request with that text, so it must hold no private detail.
        pub const Reply = union(enum) { response: Response, message: []const u8 };
        pub const Response = struct {
            status: u16,
            /// Followed only after a 301, 302, 303, 307 or 308.
            location: []const u8 = "",
            body: []const u8 = "",
        };
    };
    pub const Filesystem = struct {
        /// Host storage for /work. Files, guest calls and Node read it directly, so a
        /// backend excludes `store`. Versions come from a checksum of each file's bytes.
        backend: ?Backend = null,
        /// Absolute guest path where the backend appears. Only a backend can move it.
        root: []const u8 = "/work",
        /// Backends at their own absolute guest paths beside the private /work tree. A path
        /// reaches its longest whole-segment match. Excludes `backend` and `store`.
        mounts: []const Mount = &.{},

        pub const Backend = volume.Backend;
        /// One mount: a backend, or a live mount whose worker only `Files.claim` reaches.
        pub const Mount = struct {
            path: []const u8,
            backend: ?Backend = null,
            live: ?live.Live = null,
        };
        pub const Entries = volume.Entries;
        pub const Failure = volume.Failure;
        pub const Kind = volume.Kind;
        pub const Stat = volume.Stat;
    };
    pub const Custom = struct {
        name: []const u8,
        actions: []const Action,
        /// Guests call each action without `await` and read its value at once. The action
        /// runs during the guest's step with the cell's view. Guests need a web or Node image.
        sync: bool = false,
    };
    pub const Action = struct {
        name: []const u8,
        /// The doc comment `declarations` writes above the action.
        description: []const u8 = "",
        /// The input's JSON Schema as JSON text, which `declarations` renders as the input's
        /// type. Creation returns `error.Unsupported` for text that is not JSON.
        schema: ?[]const u8 = null,
        context: ?*anyopaque = null,
        /// Actions can run concurrently and must honor cancellation through the supplied I/O.
        run: *const fn (?*anyopaque, Io, Invocation) Io.Cancelable!Answer,
    };
    pub const Invoke = struct {
        /// The qualified tool.action name.
        name: []const u8,
        input: ?[]const u8 = null,
        id: u32 = 1,
        /// The invocation's operation ID. Null inside an action extends the action's own ID,
        /// and null elsewhere leaves it empty.
        operation_id: ?[]const u8 = null,
    };
    /// Naming `read` or `write` replaces both file lists. Null `env` and `net` inherit.
    pub const Permissions = struct {
        read: ?Names = null,
        write: ?Names = null,
        /// Keep only these variable names.
        env: ?Names = null,
        /// Exact hostnames that guest `fetch` may reach through `network`.
        net: ?Names = null,
    };
    /// One variable that Node runs read from `process.env`.
    pub const Variable = struct { name: []const u8, value: []const u8 };
    pub const Seed = struct { path: []const u8, data: []const u8 };

    /// One locale file (`src/intl/data/<tag>.zint`) under the tag its header names.
    pub const Locale = struct { tag: []const u8, bytes: []const u8 };

    /// A tsconfig `lib` name. `esnext.intl` and `esnext.temporal` select one image.
    pub const Library = enum { esnext, @"esnext.intl", @"esnext.temporal", node, web };

    pub const JavaScriptOptions = struct {
        /// Every run, cell and turn accepts erasable types unless its own `typescript` is false.
        typescript: bool = true,
        /// Libraries the guest needs. The build links one image (`-Dlib`, `-Dintl`), and
        /// create returns `error.Unsupported` for a library it lacks. Node includes Web.
        lib: []const Library = &.{},
        /// A setup image from `images.build`, which every cell restores. Create copies it and
        /// returns `error.InvalidImage` when `images.validate` would refuse it.
        image: ?[]const u8 = null,
        /// Locale files for the Intl formatter beyond English, one per tag. Create copies
        /// them and returns `error.InvalidLocale` for a damaged file, a file whose header names
        /// another tag, or a tag given twice. Snapshots bind each tag and SHA-256, so a restore
        /// with other files refuses. A build without Intl binds them but formats nothing.
        /// `locales.builtin` names every embedded locale without copies or checks, natively.
        locales: []const Locale = &.{},
        context: ?*anyopaque = null,
        limits: Limits = .{},
        storage_bytes: ?u32 = null,
        max_report_bytes: u32 = 16 << 20,
        restore_memory_bytes: ?u64 = null,
        on_event: ?*const fn (?*anyopaque, Event) Io.Cancelable!void = null,
    };
    /// Effective private roots.
    pub const Roots = struct { read: Names, write: Names };
    pub const Capabilities = struct {
        /// File grants borrow the owner's storage. Both fields are null without fs.
        cwd: ?[]const u8 = null,
        permissions: ?Roots = null,
        limits: struct { fuel: u64 = abi.bounds.fuel, memory_bytes: u32 = 64 << 20 } = .{},
        /// Variable names that Node runs read from `process.env`.
        env: Names = &.{},
        /// Hostnames that guest `fetch` may reach.
        net: Names = &.{},
        languages: Names,
        /// Custom tool names in registration order.
        tools: Names,

        /// The ABI and checkpoint identity use the same effective grants in the same order.
        pub fn write(caps: Capabilities, out: *Io.Writer) Io.Writer.Error!void {
            try std.json.Stringify.value(.{
                .cwd = caps.cwd,
                .env = caps.env,
                .languages = caps.languages,
                .limits = .{ .fuel = caps.limits.fuel, .memoryBytes = caps.limits.memory_bytes },
                .net = caps.net,
                .permissions = caps.permissions,
                .tools = caps.tools,
            }, .{}, out);
        }
    };
    /// Each omitted list inherits its parent. An empty list disables that category.
    pub const Scope = struct {
        cwd: ?[]const u8 = null,
        permissions: ?Permissions = null,
        tools: ?Names = null,
        limits: struct { fuel: ?u64 = null, memory_bytes: ?u32 = null } = .{},
    };
    pub const Create = struct {
        /// The host owns the store. Only private files and edit receipts survive restore.
        store: ?*Store = null,
        id: ?[]const u8 = null,
        tools: []const Tool = &.{},
        files: []const Seed = &.{},
        cwd: ?[]const u8 = null,
        permissions: ?Permissions = null,
        limits: @FieldType(Scope, "limits") = .{},
        /// Variables that Node runs read from `process.env`. The host's environment never leaks in.
        env: []const Variable = &.{},
        /// Every run reads this clock instead of the host's.
        clock: ?Clock = null,
        /// Every run draws these numbers and bytes instead of the host's entropy.
        random: ?Random = null,
    };
    pub const Exec = struct {
        /// Names this run and starts each operation ID of its calls. On a runtime with a
        /// store, each `fetch` hop is saved under the name, the order of the run's `fetch`
        /// calls and the hop. A rerun with the same name returns saved replies. A hop sent
        /// without a saved reply refuses as `Uncertain` and never goes out again. Null takes
        /// 16 random hex digits, or extends the operation ID of the action that starts it.
        id: ?[]const u8 = null,
        /// Immutable JSON text for this run alone, as for `Options.context`.
        context: ?[]const u8 = null,
        /// Single-use binary inputs for this run, as for `Options.bytes`.
        bytes: []const Bytes = &.{},
        /// Receives each event once in emission order, including `cell.emit` messages.
        on_event: ?*const fn (?*anyopaque, Event) Io.Cancelable!void = null,
        /// Passed to `on_event`.
        event_context: ?*anyopaque = null,
        tools: ?Names = null,
        limits: @FieldType(Scope, "limits") = .{},
        /// Filled when the run returns `Failed`, `Denied` or `Limited`.
        diagnostics: ?*Diagnostics = null,
    };
    fn contains(names: Names, name: []const u8) bool {
        for (names) |item| if (std.mem.eql(u8, item, name)) return true;
        return false;
    }

    fn validate(names: Names) Admission!void {
        for (names, 0..) |name, i| {
            if (name.len == 0 or contains(names[0..i], name)) return error.Unsupported;
        }
    }

    // Only a value that names file roots replaces them. Env and net alone leave them unchanged.
    fn filesNamed(permissions: ?Permissions) ?Permissions {
        const p = permissions orelse return null;
        return if (p.read != null or p.write != null) p else null;
    }

    fn hosts(shared: *Shared, names: Names) Admission!Names {
        try validate(names);
        for (names) |name| for (name) |c| {
            if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '.' and c != '-')
                return error.Unsupported;
        };
        return shared.arena.allocator().dupe([]const u8, names);
    }

    // The owner copies each variable once. Views keep names and borrow these values.
    fn environment(shared: *Shared, variables: []const Variable) Admission!Names {
        const gpa = shared.arena.allocator();
        const copies = try gpa.alloc(Variable, variables.len);
        const names = try gpa.alloc([]const u8, variables.len);
        for (variables, copies, names, 0..) |variable, *copy, *name, i| {
            const bad = std.mem.indexOfAny(u8, variable.name, "=\x00") != null;
            if (bad or std.mem.indexOfScalar(u8, variable.value, 0) != null)
                return error.Unsupported;
            copy.* = .{
                .name = try gpa.dupe(u8, variable.name),
                .value = try gpa.dupe(u8, variable.value),
            };
            name.* = copy.name;
            if (variable.name.len == 0 or contains(names[0..i], variable.name))
                return error.Unsupported;
        }
        shared.env = copies;
        return names;
    }

    /// The allocator and I/O implementation must outlive this owner and all active runs.
    pub fn create(gpa: Allocator, io: Io, options: Create) Admission!Runtime {
        return install(gpa, io, options, true, false);
    }

    /// Claim a stored private volume. JavaScript starts fresh, without replaying any work.
    pub fn restore(gpa: Allocator, io: Io, options: Create) Admission!Runtime {
        return install(gpa, io, options, true, true);
    }

    /// Install only explicit tools. An empty list grants neither files nor JavaScript.
    pub fn createLite(gpa: Allocator, io: Io, options: Create) Admission!Runtime {
        return install(gpa, io, options, false, false);
    }

    pub fn restoreLite(gpa: Allocator, io: Io, options: Create) Admission!Runtime {
        return install(gpa, io, options, false, true);
    }

    fn validName(name: []const u8) bool {
        if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
        for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
        // The proxy reserves Object.prototype and promise hooks.
        return !contains(&.{
            "then",                 "__proto__",        "constructor",
            "toString",             "valueOf",          "hasOwnProperty",
            "propertyIsEnumerable", "isPrototypeOf",    "toLocaleString",
            "__defineGetter__",     "__defineSetter__", "__lookupGetter__",
            "__lookupSetter__",
        }, name);
    }

    fn register(shared: *Shared, tools: []const Tool) Admission!Names {
        const gpa = shared.arena.allocator();
        var names: std.ArrayList([]const u8) = .empty;
        var custom: std.ArrayList(Custom) = .empty;
        for (tools) |entry| {
            if (entry != .custom) continue;
            const spec = entry.custom;
            if (!validName(spec.name) or spec.actions.len == 0 or contains(&.{
                "js",           "fs",           "sh", "py",     "net",    "scope", "close",
                "capabilities", "declarations", "id", "invoke", "revoke",
            }, spec.name) or contains(names.items, spec.name)) return error.Unsupported;
            if (shared.search and std.mem.eql(u8, spec.name, "search")) return error.Unsupported;
            const name = try gpa.dupe(u8, spec.name);
            const actions = try gpa.dupe(Action, spec.actions);
            for (actions, 0..) |*item, i| {
                if (!validName(item.name)) return error.Unsupported;
                for (actions[0..i]) |prior| {
                    if (std.mem.eql(u8, item.name, prior.name)) return error.Unsupported;
                }
                item.name = try gpa.dupe(u8, item.name);
                item.description = try gpa.dupe(u8, item.description);
                if (item.schema) |schema| {
                    sdk_declarations.validate(gpa, schema) catch |err| return switch (err) {
                        error.OutOfMemory => error.OutOfMemory,
                        error.InvalidSchema => error.Unsupported,
                    };
                    item.schema = try gpa.dupe(u8, schema);
                }
            }
            try names.append(gpa, name);
            try custom.append(gpa, .{ .name = name, .actions = actions, .sync = spec.sync });
        }
        shared.custom = custom.items;
        if (shared.network != null) try names.append(gpa, "net");
        if (shared.search) try names.append(gpa, "search");
        return names.items;
    }

    /// Whether this build's image links `name`, so a JavaScript tool can select it.
    pub fn linked(name: Library) bool {
        const image = backend.image_library;
        assert(image.lib <= 2);
        return switch (name) {
            .esnext => true,
            .@"esnext.intl", .@"esnext.temporal" => image.intl,
            .web => image.lib >= 1,
            .node => image.lib == 2,
        };
    }

    fn install(
        gpa: Allocator,
        io: Io,
        options: Create,
        defaults: bool,
        claim: bool,
    ) Admission!Runtime {
        if (claim and options.files.len != 0) return error.Unsupported;
        if ((claim or options.id != null) and options.store == null) return error.Unsupported;
        var js: ?JavaScriptOptions = null;
        var files = false;
        var external: ?Filesystem.Backend = null;
        var mounts: []const Filesystem.Mount = &.{};
        var fs_root: []const u8 = "/work";
        var transport: ?Network = null;
        var has_shell = false;
        var has_python = false;
        var has_search = false;
        for (options.tools) |entry| switch (entry) {
            .js => |opts| if (js != null) return error.Unsupported else {
                js = opts;
            },
            .fs => |opts| if (files) return error.Unsupported else {
                files = true;
                external = opts.backend;
                mounts = opts.mounts;
                fs_root = opts.root;
            },
            .net => |opts| if (transport != null) return error.Unsupported else {
                transport = opts;
            },
            // A core built without the shell refuses the tool at creation.
            .sh => if (has_shell or @hasDecl(shell, "unavailable")) return error.Unsupported else {
                has_shell = true;
            },
            .py => if (has_python or !sdk_python.available) return error.Unsupported else {
                has_python = true;
            },
            .search => if (has_search) return error.Unsupported else {
                has_search = true;
            },
            .custom => {},
        };
        const allowed = if (options.permissions) |p| p.net orelse &.{} else &.{};
        // A grant without a transport could never send, so it is a configuration error.
        if (allowed.len != 0 and transport == null) return error.Unsupported;
        if (defaults) {
            if (js == null) js = .{};
            files = true;
        }
        if (!files and (options.files.len != 0 or options.store != null)) return error.Unsupported;
        if (external != null and options.store != null) return error.Unsupported;
        if (mounts.len != 0 and external != null) return error.Unsupported;
        // A store keeps only a read-only mount's edits. A writable backend keeps no receipts.
        for (mounts) |m| if ((m.backend == null) == (m.live == null)) return error.Unsupported;
        if (options.store != null) for (mounts) |m| {
            const lower = m.backend orelse continue;
            if (lower.write != null) return error.Unsupported;
        };
        if (external == null and !std.mem.eql(u8, fs_root, "/work")) return error.Unsupported;
        const javascript_options = js orelse JavaScriptOptions{};
        for (javascript_options.lib) |name| if (!linked(name)) return error.Unsupported;
        const shared = try gpa.create(Shared);
        errdefer gpa.destroy(shared);
        shared.* = .{
            .allocator = gpa,
            .arena = .init(gpa),
            .io = io,
            .typescript = javascript_options.typescript,
            .js = undefined,
            .has_js = js != null,
            .clock = options.clock,
            .random = options.random,
            .network = transport,
            .search = has_search,
        };
        errdefer shared.arena.deinit();
        if (javascript_options.image) |bytes| {
            try images.validate(bytes);
            // Cells read the image's frozen heap in place, so its cells keep the heap's alignment.
            const copy = try shared.arena.allocator().alignedAlloc(u8, .@"16", bytes.len);
            @memcpy(copy, bytes);
            shared.image = copy;
        }
        shared.locales = .{ .list = try ownLocales(shared.arena.allocator(), javascript_options.locales) };
        const names = try register(shared, options.tools);
        errdefer if (shared.tree) |*tree| tree.deinit();
        errdefer shared.dropOverlays();
        errdefer if (shared.stored) |store| store.deinit();
        if (files) {
            shared.tree = .init(gpa);
            if (external) |remote|
                try shared.tree.?.setRoot(fs_root, try shared.writable(fs_root, remote));
            for (mounts) |m| {
                const lower = m.backend orelse {
                    try shared.tree.?.mount(m.path, live.refusing());
                    const arena = shared.arena.allocator();
                    try shared.lives.append(arena, .{
                        .path = try arena.dupe(u8, m.path),
                        .live = try m.live.?.owned(arena),
                    });
                    continue;
                };
                try shared.tree.?.mount(m.path, try shared.writable(m.path, lower));
            }
            const top = shared.tree.?.root;
            for (options.files) |seed| _ = try shared.tree.?.apply(.{ .cwd = top, .read = top, .write = top }, .{
                .op = .seed,
                .path = seed.path,
                .a = seed.data,
                .time = shared.fileTime(),
            });
            if (options.store) |store| {
                var read: [volume.max_roots]u8 = undefined;
                var write: [volume.max_roots]u8 = undefined;
                try shared.preload(store, options.id orelse "default");
                shared.stored = try stores.Owner.open(gpa, store, options.id orelse "default", shared.machine(), .{
                    .cwd = options.cwd orelse "/work",
                    .read = if (filesNamed(options.permissions)) |p| try Policy.roots(&read, p.read orelse &.{}) else "/work",
                    .write = if (filesNamed(options.permissions)) |p| try Policy.roots(&write, p.write orelse &.{}) else "/work",
                }, &shared.tree.?, claim);
                shared.identity = shared.stored.?.image.machine;
                var scratch: Arena = .init(gpa);
                defer scratch.deinit();
                try journal.adopt(shared.stored.?, scratch.allocator());
                try shared.storeOverlays(store, shared.stored.?.id, claim);
            }
        }
        const root_path: []const u8 = if (shared.tree) |tree| tree.root else "/work";
        // Each mount joins the tree in the default grants.
        const tree_mounts = if (shared.tree) |tree| tree.mounts.items else &.{};
        const mounted = if (shared.tree != null and shared.tree.?.private) tree_mounts else &.{};
        const root_list = try shared.arena.allocator().alloc([]const u8, 1 + mounted.len);
        root_list[0] = root_path;
        for (mounted, root_list[1..]) |m, *entry| entry.* = m.path;
        var joined: [volume.max_roots]u8 = undefined;
        const granted = try shared.arena.allocator().dupe(u8, try Policy.roots(&joined, root_list));
        const ceiling: Policy = .{
            .shared = shared,
            .files = files,
            .access = .{ .cwd = root_path, .read = granted, .write = granted },
            .grants = .{
                .cwd = if (files) root_path else null,
                .permissions = if (files) .{ .read = root_list, .write = root_list } else null,
                .languages = try languageNames(shared.arena.allocator(), js != null, has_shell, has_python),
                .tools = names,
                .env = try environment(shared, options.env),
                .net = try hosts(shared, allowed),
                // A host may grant up to `max_fuel`. Without its own fuel a run takes `fuel`.
                .limits = .{ .fuel = abi.bounds.max_fuel },
            },
        };
        const root = try ceiling.view(.{
            .limits = .{
                .fuel = options.limits.fuel orelse abi.bounds.fuel,
                .memory_bytes = options.limits.memory_bytes,
            },
            .cwd = options.cwd,
            .permissions = options.permissions,
        });
        shared.js = configure(root.js, javascript_options);
        // Each mount prepares now. A host that answers later retries through `prepare`.
        root.fs.prepare() catch |err| if (err != error.Pending) return err;
        if (shared.stored) |store| try store.publish();
        return .{
            .id = if (shared.stored) |store| store.id else null,
            .js = &shared.js,
            .fs = root.fs,
            .sh = root.sh,
            .py = root.py,
            .net = .{ .owner = shared },
            .capabilities = root.capabilities,
            .owner = shared,
        };
    }

    fn languageNames(arena: Allocator, js: bool, sh_tool: bool, py_tool: bool) Allocator.Error!Names {
        var out: std.ArrayList([]const u8) = .empty;
        if (js) try out.append(arena, "js");
        if (sh_tool) try out.append(arena, "sh");
        if (py_tool) try out.append(arena, "py");
        assert(out.items.len <= 3);
        return out.items;
    }

    fn configure(scoped: Scoped, javascript_options: JavaScriptOptions) JavaScript {
        const policy = scoped.link.branch().policy.?;
        const shared = policy.shared;
        // Cell.budget adds an interval. Zero means unbounded, so reject it on cell entry.
        const checks = (policy.grants.limits.fuel / 10_000) -| 1;
        var limits = javascript_options.limits;
        limits.max_checks = @min(checks, Limits.cap(limits.max_checks orelse 0, checks));
        const memory = policy.grants.limits.memory_bytes;
        limits.memory_bytes = @min(memory, limits.memory_bytes orelse memory);
        return .{
            .scoped = scoped,
            .session = .{ .view = .{
                .allocator = shared.allocator,
                .shared = shared,
                .policy = policy,
                .config = .{
                    .host = .{
                        .actions = true,
                        .context = javascript_options.context,
                        .on_event = javascript_options.on_event,
                    },
                    .limits = limits,
                    .storage_bytes = javascript_options.storage_bytes,
                    .max_report_bytes = javascript_options.max_report_bytes,
                    .restore_memory_bytes = javascript_options.restore_memory_bytes,
                },
            } },
        };
    }

    /// The owner retains each view's grants until deinit. A view can revoke its own subtree.
    /// Why the last restore on this runtime refused its snapshot's locales: `locale TAG
    /// differs`, `locale TAG missing` or `locale TAG extra`, or empty. A restore that returns
    /// `error.StaleSnapshot` for another reason leaves it empty.
    pub fn localeRefusal(self: *const Runtime) []const u8 {
        const shared = self.owner;
        assert(shared.refusal_len <= refusal_bytes);
        return shared.refusal[0..shared.refusal_len];
    }

    pub fn scope(self: Runtime, options: Scope) Admission!View {
        return self.js.scoped.link.scope(options);
    }

    /// The TypeScript declaration of the tools this runtime grants, owned by the caller.
    pub fn declarations(self: Runtime, gpa: Allocator) Allocator.Error![]u8 {
        return declare(self.owner, self.capabilities, gpa);
    }

    // Custom tools keep the owner's registration order, and creation validated each schema.
    fn declare(shared: *const Shared, capabilities: Capabilities, gpa: Allocator) Allocator.Error![]u8 {
        var arena = Arena.init(gpa);
        defer arena.deinit();
        const scratch = arena.allocator();
        var tools: std.ArrayList(sdk_declarations.Tool) = .empty;
        for (shared.custom) |spec| {
            if (!contains(capabilities.tools, spec.name)) continue;
            const actions = try scratch.alloc(sdk_declarations.Action, spec.actions.len);
            for (spec.actions, actions) |item, *entry| entry.* = .{
                .name = item.name,
                .description = item.description,
                .schema = item.schema,
            };
            try tools.append(scratch, .{ .name = spec.name, .sync = spec.sync, .actions = actions });
        }
        assert(tools.items.len <= capabilities.tools.len);
        const text = sdk_declarations.write(scratch, .{
            .js = contains(capabilities.languages, "js"),
            .py = contains(capabilities.languages, "py"),
            .sh = contains(capabilities.languages, "sh"),
            .fs = capabilities.permissions != null,
            .net = if (contains(capabilities.tools, "net")) capabilities.net else null,
            .search = contains(capabilities.tools, "search"),
            .tools = tools.items,
        }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidSchema => unreachable,
        };
        return gpa.dupe(u8, text);
    }

    /// The custom actions `granted` names, for `search`. The entries live in `arena` and
    /// borrow the registration.
    fn searchEntries(
        arena: Allocator,
        shared: *const Shared,
        granted: Names,
    ) Allocator.Error![]sdk_search.Entry {
        // A set, since a scan of the grants for each tool grows with the square of the tools.
        var names: std.StringHashMapUnmanaged(u32) = .empty;
        for (granted) |name| try names.put(arena, name, 0);
        var entries: std.ArrayList(sdk_search.Entry) = .empty;
        var tools: u32 = 0;
        for (shared.custom) |spec| {
            if (!names.contains(spec.name)) continue;
            tools += 1;
            for (spec.actions) |item| try entries.append(arena, .{
                .tool = spec.name,
                .action = item.name,
                .description = item.description,
                .schema = item.schema,
                .sync = spec.sync,
            });
        }
        // Registration refuses a tool without actions.
        assert(entries.items.len >= tools);
        assert(tools <= granted.len);
        return entries.items;
    }

    /// Invoke a custom action. Its reply borrows the input or the provider's bytes.
    pub fn invoke(self: Runtime, options: Invoke) (Admission || Io.Cancelable)!Answer {
        return self.js.scoped.link.branch().policy.?.borrow().invoke(options);
    }

    /// Admit `invoke` without running its handler. The caller owns the result.
    pub fn invoking(self: Runtime, options: Invoke) (Admission || Io.Cancelable)!*Invoking {
        return Invoking.begin(self.js.scoped.link.branch().policy.?.borrow(), options);
    }

    pub fn close(self: Runtime) void {
        const shared = self.owner;
        _ = shared.stopping.fetchAdd(1, .acquire);
        defer _ = shared.stopping.fetchSub(1, .release);
        shared.mutex.lockUncancelable(shared.io);
        defer shared.mutex.unlock(shared.io);
        if (shared.closed.isSet()) return;
        shared.closed.set(shared.io);
        shared.wakeClosed();
    }

    pub fn deinit(self: *Runtime) void {
        const shared = self.owner;
        self.close();
        assert(shared.active.first == null);
        assert(shared.active.last == null);
        assert(shared.pending == 0);
        if (shared.stored) |store| store.deinit();
        if (shared.tree) |*tree| tree.deinit();
        shared.dropOverlays();
        shared.arena.deinit();
        shared.allocator.destroy(shared);
        self.* = undefined;
    }

    pub const View = struct {
        fs: Files,
        js: Scoped,
        sh: Shell,
        py: Python,
        capabilities: Capabilities,

        pub fn scope(self: View, options: Scope) Admission!View {
            var view = try self.js.link.scope(options);
            view.fs.metered = self.fs.metered;
            return view;
        }

        /// The TypeScript declaration of the tools this view grants, owned by the caller.
        pub fn declarations(self: View, gpa: Allocator) Allocator.Error![]u8 {
            return declare(self.js.link.branch().shared, self.capabilities, gpa);
        }

        /// Close this view and its descendants, leaving siblings and the owner live.
        pub fn revoke(self: View) void {
            self.js.link.revoke();
        }

        /// Invoke a custom action under this view's grants and any enclosing call's budget.
        pub fn invoke(self: View, options: Invoke) (Admission || Io.Cancelable)!Answer {
            const pending = try Invoking.begin(self, options);
            defer pending.deinit();
            const handler = pending.handler;
            const answer = try handler.run(handler.context, pending.policy.shared.io, pending.invocation);
            return pending.finish(answer);
        }
    };

    /// One admitted `invoke` whose handler runs outside the SDK, as a host's C ABI driver
    /// runs it. `begin` checks the route, input budget and JSON, then holds one handler
    /// admission and an invocation view until `deinit`. The caller owns the result, and the
    /// options' strings must outlive it.
    pub const Invoking = struct {
        scratch: Arena,
        policy: Policy,
        job: Job,
        child: Policy = undefined,
        handler: Action = undefined,
        invocation: Invocation = undefined,
        /// The action belongs to a synchronous tool, which the host answers during the call.
        sync: bool = false,
        /// Numbers the handler's own nested calls.
        nested: u32 = 0,
        acquired: bool = false,
        bound: bool = false,

        pub fn begin(view: View, options: Invoke) (Admission || Io.Cancelable)!*Invoking {
            const shared = view.js.link.branch().shared;
            const self = try shared.allocator.create(Invoking);
            self.* = .{
                .scratch = .init(shared.allocator),
                .policy = undefined,
                .job = .{ .shared = shared, .policy = &self.policy },
            };
            errdefer self.deinit();
            self.policy = try view.js.link.snapshot(self.scratch.allocator(), .{});
            self.job.meter.limits = self.policy.grants.limits;
            try shared.io.checkCancel();
            // The call borrows the options' strings, since an answer may return its input.
            const call: Call = .{
                .id = options.id,
                .tool = options.name,
                .input = options.input orelse "null",
                .omitted = options.input == null,
            };
            const route = self.job.action(call) orelse return error.Denied;
            if (route != .custom) return error.Denied;
            if (!self.job.charge(call.input.len, true)) {
                if (self.policy.closed()) return error.Closed;
                return error.Limit;
            }
            if (!try std.json.validate(shared.allocator, call.input)) return error.InvalidJson;
            try shared.acquire(&self.policy);
            self.acquired = true;
            const origin = view.js.link.branch().policy.?.operation;
            const scratch = self.scratch.allocator();
            const operation: []const u8 = if (options.operation_id) |text|
                try scratch.dupe(u8, text)
            else
                try origin.next(shared, scratch) orelse "";
            try self.job.invocation(&self.child);
            self.bound = true;
            self.child.operation = if (operation.len == 0) .{} else .{ .prefix = operation, .count = &self.nested };
            var child_view = self.child.borrow();
            child_view.fs.metered = true;
            self.handler = route.custom;
            const tool_name = call.tool[0 .. std.mem.indexOfScalar(u8, call.tool, '.') orelse 0];
            self.sync = for (shared.custom) |spec| {
                if (std.mem.eql(u8, spec.name, tool_name)) break spec.sync;
            } else false;
            self.invocation = .{
                .runtime = child_view,
                .id = call.id,
                .name = call.tool,
                .input = call.input,
                .omitted = call.omitted,
                .operation_id = operation,
                .allocator = shared.allocator,
            };
            assert(self.acquired);
            assert(self.bound);
            return self;
        }

        /// Whether the view that admitted this invoke closed, so its answer can never arrive.
        pub fn closed(self: *const Invoking) bool {
            return self.policy.closed();
        }

        /// Charge the handler's reply to the call tree. A reply over budget fails with
        /// `error.Limit`, apart from any message the handler chose.
        pub fn finish(self: *Invoking, answer: Answer) Admission!Answer {
            assert(self.bound);
            const size = switch (answer) {
                inline else => |data| data.len,
            };
            if (!self.job.charge(size, false)) {
                if (self.policy.closed()) return error.Closed;
                return error.Limit;
            }
            return answer;
        }

        pub fn deinit(self: *Invoking) void {
            const gpa = self.job.shared.allocator;
            if (self.bound) self.job.expire(self.child.branch.?);
            if (self.acquired) self.job.shared.release();
            if (self.job.meter.tree) |tree| tree.release();
            self.scratch.deinit();
            gpa.destroy(self);
        }
    };

    // Explicit scopes keep one branch until deinit. Invocation branches reuse at most
    // max_pending slots. Validate each generation under the owner lock before following it.
    const Branch = struct {
        shared: *Shared,
        generation: u64 = 0,
        parent: ?Link = null,
        revoked: bool = false,
        policy: ?*const Policy = null,

        fn bind(self: *Branch, policy: *Policy) void {
            assert(self.policy == null);
            self.parent = policy.branch;
            self.policy = policy;
            self.revoked = false;
            policy.branch = .{ .ptr = self, .generation = self.generation };
        }
    };

    const Link = struct {
        ptr: *anyopaque,
        generation: u64,

        fn interpreter(self: Link, lang: script.Language) Error!CellContext {
            if (!has_scripts) return error.CapabilityDenied;
            const b = self.branch();
            const shared = b.shared;
            shared.mutex.lockUncancelable(shared.io);
            defer shared.mutex.unlock(shared.io);
            if (!self.valid()) return error.Closed;
            if (b.parent != null) return error.Unsupported;
            if (!contains(b.policy.?.grants.languages, @tagName(lang))) return error.CapabilityDenied;
            return .{ .allocator = shared.allocator, .shared = shared, .policy = b.policy.?, .interpreter = lang };
        }

        /// A cell that runs `request` as `exec` does, when a tool or a lazy file can make the
        /// run wait. Null when nothing can: the caller then runs the script at once.
        fn waiting(self: Link, lang: script.Language, request: script.Request) Admission!?Cell {
            assert(request.exec == true);
            if (!has_scripts) return null;
            const view: CellContext = view: {
                const b = self.branch();
                const shared = b.shared;
                shared.mutex.lockUncancelable(shared.io);
                defer shared.mutex.unlock(shared.io);
                if (!self.valid()) return error.Closed;
                const p = b.policy.?;
                if (p.closedLocked()) return error.Closed;
                if (!contains(p.grants.languages, @tagName(lang))) return error.Denied;
                if (!shared.lazy(p) and !shared.reaches(p)) return null;
                break :view .{ .allocator = shared.allocator, .shared = shared, .policy = p, .interpreter = lang };
            };
            assert(view.interpreter != null);
            return try Cell.spawnRequest(view, request, .{});
        }

        fn branch(self: Link) *Branch {
            return @ptrCast(@alignCast(self.ptr));
        }

        fn valid(self: Link) bool {
            const b = self.branch();
            return b.generation == self.generation and !b.revoked and b.policy != null;
        }

        fn snapshot(self: Link, gpa: Allocator, options: Scope) Admission!Policy {
            const b = self.branch();
            b.shared.mutex.lockUncancelable(b.shared.io);
            defer b.shared.mutex.unlock(b.shared.io);
            if (!self.valid()) return error.Closed;
            return b.policy.?.narrow(gpa, options);
        }

        fn scope(self: Link, options: Scope) Admission!View {
            const b = self.branch();
            b.shared.mutex.lockUncancelable(b.shared.io);
            defer b.shared.mutex.unlock(b.shared.io);
            if (!self.valid()) return error.Closed;
            return b.policy.?.view(options);
        }

        fn revoke(self: Link) void {
            const b = self.branch();
            _ = b.shared.stopping.fetchAdd(1, .acquire);
            defer _ = b.shared.stopping.fetchSub(1, .release);
            b.shared.mutex.lockUncancelable(b.shared.io);
            defer b.shared.mutex.unlock(b.shared.io);
            if (!self.valid()) return;
            b.revoked = true;
            b.shared.wakeClosed();
        }
    };

    const Policy = struct {
        shared: *Shared,
        branch: ?Link = null,
        temporary_tools: bool = false,
        meter: ?*Meter = null,
        parent_tree: ?*backend.Cell.Tree = null,
        depth: u8 = 0,
        grants: Capabilities,
        files: bool,
        access: volume.Access = .{},
        /// An action's own operation ID, which its nested calls and runs extend.
        operation: Operation = .{},
        /// The operation ID of the `js.exec` call a child cell answers, which scopes the IDs
        /// of the child's Node file changes. Empty for a root cell, which uses its run's ID.
        scope: []const u8 = "",

        const Operation = struct {
            prefix: []const u8 = "",
            /// Numbers the nested calls under the owner's lock. The action's flight owns it.
            count: ?*u32 = null,

            // The next nested ID, owned by `gpa`, or null outside an action.
            fn next(self: Operation, shared: *Shared, gpa: Allocator) Allocator.Error!?[]u8 {
                const count = self.count orelse return null;
                assert(self.prefix.len != 0);
                shared.mutex.lockUncancelable(shared.io);
                count.* += 1;
                const n = count.*;
                shared.mutex.unlock(shared.io);
                assert(n != 0);
                return try gpa.print("{s}/{d}", .{ self.prefix, n });
            }
        };

        fn toolNames(self: Policy, gpa: Allocator) Allocator.Error!Names {
            const tools = self.grants.tools;
            // Guests reach JavaScript and Python, not the shell, through `tools`.
            const js: u32 = @intFromBool(contains(self.grants.languages, "js"));
            const py: u32 = @intFromBool(contains(self.grants.languages, "py"));
            const count = js + py + @intFromBool(self.files) + tools.len;
            const result = try gpa.alloc([]const u8, count);
            if (js != 0) result[0] = "js";
            if (py != 0) result[js] = "py";
            if (self.files) result[js + py] = "fs";
            @memcpy(result[result.len - tools.len ..], tools);
            return result;
        }

        /// The owner's variables that this view's `env` grant names, in creation order, as
        /// shell runs export them. The entries borrow the owner's copies, and `arena` owns
        /// the slice.
        fn exported(self: Policy, arena: Allocator) Allocator.Error![]shell.Entry {
            const all = self.shared.env;
            const kept = try arena.alloc(shell.Entry, all.len);
            var n: usize = 0;
            for (all) |variable| if (contains(self.grants.env, variable.name)) {
                kept[n] = .{ .name = variable.name, .value = variable.value };
                n += 1;
            };
            assert(n <= self.grants.env.len);
            assert(n <= all.len);
            return kept[0..n];
        }

        /// The variables of `exported` as the `NAME=VALUE` strings of a Python run's
        /// `os.environ`, each owned by `arena`.
        fn environ(self: Policy, arena: Allocator) Allocator.Error![]const []const u8 {
            const entries = try self.exported(arena);
            const strings = try arena.alloc([]const u8, entries.len);
            for (entries, strings) |entry, *string| {
                string.* = try arena.print("{s}={s}", .{ entry.name, entry.value });
            }
            assert(strings.len == entries.len);
            return strings;
        }

        fn closedLocked(self: *const Policy) bool {
            if (self.shared.closed.isSet()) return true;
            var next = self.branch;
            while (next) |link| : (next = link.branch().parent) {
                if (!link.valid()) return true;
            }
            return false;
        }

        fn closed(self: *const Policy) bool {
            const shared = self.shared;
            shared.mutex.lockUncancelable(shared.io);
            defer shared.mutex.unlock(shared.io);
            return self.closedLocked();
        }

        /// What a nested script on a handler's view borrows from: the tree of the cell that
        /// waits on the handler, or the run's shared tree. Null on an owner's view, whose
        /// scripts spend its own grant. The caller holds the owner's lock.
        fn lender(self: *const Policy) Error!?Lender {
            const meter = self.meter orelse return null;
            if (self.parent_tree) |tree| return .{ .tree = tree };
            if (meter.tree == null) {
                const limits = meter.limits;
                const shared = self.shared;
                meter.tree = try backend.Cell.Tree.create(limits.memory_bytes, limits.fuel, shared.image, &shared.locales);
            }
            assert(meter.tree != null);
            return .{ .tree = meter.tree.? };
        }

        /// The budget of a script this view runs, borrowed from `caller` or, on a handler's
        /// view, from `lender`. A handler's script also takes one of the run's calls, as its
        /// `js.exec` does. A script that `keeps` its interpreter across waits leaves heap for
        /// the cell and the handlers that run meanwhile. The caller holds the owner's lock.
        fn scriptBudget(self: *const Policy, caller: ?Caller, keeps: bool) Error!Stepping.Budget {
            const limits = self.grants.limits;
            const from = if (caller) |c| c.lender else try self.lender() orelse
                return .{ .fuel = limits.fuel, .memory = limits.memory_bytes };
            const depth = if (caller) |c| c.depth else self.depth;
            if (depth >= max_depth) return error.Limit;
            if (caller == null) {
                const meter = self.meter.?;
                if (meter.calls == max_pending) return error.Limit;
                meter.calls += 1;
            }
            var loan = try from.lend(limits);
            if (keeps) {
                var shared_limits = limits;
                shared_limits.memory_bytes = @intCast(@max(loan.memory / 2, loan.memory -| kept_heap));
                from.close(loan, 0);
                loan = try from.lend(shared_limits);
            }
            return .{
                .fuel = loan.fuel,
                .memory = @intCast(loan.memory),
                .depth = depth + 1,
                .lender = from,
                .loan = loan,
            };
        }

        /// What a waiting script leaves of the heap it could borrow, at most half of it.
        const kept_heap = 8 << 20;

        /// A run of a script on this view's files, variables and `budget`, whose calls `calls`
        /// answers with `context`. `arena` holds the variables. The caller holds the lock.
        fn scriptPass(
            self: *const Policy,
            arena: Allocator,
            budget: Stepping.Budget,
            context: *anyopaque,
            calls: ScriptCalls,
        ) Allocator.Error!script.Pass {
            const shared = self.shared;
            return .{
                .gpa = shared.allocator,
                .arena = arena,
                .tree = if (self.files and shared.tree != null) &shared.tree.? else null,
                .access = self.access,
                .fuel = budget.fuel,
                .memory = budget.memory,
                .depth = budget.depth,
                .left = budget.fuel,
                .env = try self.exported(arena),
                .environ = try self.environ(arena),
                .py = sdk_python.available and contains(self.grants.languages, "py"),
                .unread = &.{},
                .context = context,
                .issue = calls.issue,
                .record = calls.record,
                .registered = calls.registered,
                .interrupted = calls.interrupted,
            };
        }

        /// Starts a script in place, with the clocks and entropy an `exec` run reads.
        fn startLive(self: *const Policy, lang: script.Language, input: script.Request, pass: script.Pass) Error!*script.Live {
            const shared = self.shared;
            var run = pass;
            if (comptime sdk_python.available) {
                run.time = shared.fileTime();
                run.clock = .{ .context = shared, .clock = Shared.pythonClock, .entropy = Shared.pythonEntropy };
            }
            return script.Live.create(shared.allocator, lang, input, run);
        }

        fn narrow(self: Policy, gpa: Allocator, options: Scope) Admission!Policy {
            if (self.closedLocked()) return error.Closed;
            var child = self;
            if (options.tools) |names| {
                try validate(names);
                for (names) |name| {
                    if (self.files and std.mem.eql(u8, name, "fs")) continue;
                    if (contains(self.grants.languages, name)) continue;
                    if (!contains(self.grants.tools, name)) return error.Denied;
                }
                var kept: std.ArrayList([]const u8) = .empty;
                for (self.grants.tools) |name| {
                    if (contains(names, name)) try kept.append(gpa, name);
                }
                child.grants.tools = kept.items;
                child.temporary_tools = true;
                child.files = contains(names, "fs");
                if (!child.files) {
                    child.grants.cwd = null;
                    child.grants.permissions = null;
                }
                var languages: std.ArrayList([]const u8) = .empty;
                for (self.grants.languages) |name| {
                    if (contains(names, name)) try languages.append(gpa, name);
                }
                child.grants.languages = languages.items;
            } else if (self.temporary_tools) {
                // A nested run may outlive the caller's scratch after cancellation.
                child.grants.tools = try gpa.dupe([]const u8, self.grants.tools);
            }
            if (options.permissions) |p| if (p.env) |names| {
                try validate(names);
                for (names) |name| if (!contains(self.grants.env, name)) return error.Denied;
                child.grants.env = try gpa.dupe([]const u8, names);
            };
            if (options.permissions) |p| if (p.net) |names| {
                try validate(names);
                for (names) |name| if (!contains(self.grants.net, name)) return error.Denied;
                child.grants.net = try gpa.dupe([]const u8, names);
            };
            const base = self.grants.limits;
            const fuel = options.limits.fuel orelse base.fuel;
            const memory = options.limits.memory_bytes orelse base.memory_bytes;
            if (fuel == 0 or fuel > base.fuel) return error.Limit;
            // The Node image and the collector's reserve exceed 1 MiB before guest code runs.
            if (memory < 2 << 20 or memory > base.memory_bytes) return error.Limit;
            child.grants.limits = .{ .fuel = fuel, .memory_bytes = memory };
            return child;
        }

        fn view(self: Policy, options: Scope) Admission!View {
            const gpa = self.shared.arena.allocator();
            var narrowed = try self.narrow(gpa, options);
            narrowed.temporary_tools = false;
            const named = filesNamed(options.permissions);
            if (options.cwd != null or named != null) {
                const tree = if (self.shared.tree) |*t| t else return error.Unsupported;
                if (!self.files) return error.Denied;
                var read: [volume.max_roots]u8 = undefined;
                var write: [volume.max_roots]u8 = undefined;
                const a = if (named) |p| try roots(&read, p.read orelse &.{}) else self.access.read;
                const b = if (named) |p| try roots(&write, p.write orelse &.{}) else self.access.write;
                const path = options.cwd orelse self.access.cwd;
                _ = try tree.apply(self.access, .{ .op = .scope, .path = path, .a = a, .b = b });
                if (options.cwd != null) narrowed.access.cwd = try gpa.dupe(u8, path);
                if (narrowed.files) narrowed.grants.cwd = narrowed.access.cwd;
                if (named != null) {
                    narrowed.access.read = try gpa.dupe(u8, a);
                    narrowed.access.write = try gpa.dupe(u8, b);
                    if (narrowed.files) narrowed.grants.permissions = .{
                        .read = try paths(gpa, narrowed.access.read),
                        .write = try paths(gpa, narrowed.access.write),
                    };
                }
            }
            const child = try gpa.create(Policy);
            child.* = narrowed;
            const branch = try gpa.create(Branch);
            branch.* = .{ .shared = self.shared };
            branch.bind(child);
            return child.borrow();
        }

        fn paths(gpa: Allocator, encoded: []const u8) Admission!Names {
            var result: std.ArrayList([]const u8) = .empty;
            var it = std.mem.tokenizeScalar(u8, encoded, 0);
            while (it.next()) |path| try result.append(gpa, path);
            return result.items;
        }

        fn borrow(child: *const Policy) View {
            return .{
                .js = .{ .link = child.branch.? },
                .fs = .{ .view = child.branch.? },
                .sh = .{ .link = child.branch.? },
                .py = .{ .link = child.branch.? },
                .capabilities = child.grants,
            };
        }

        fn roots(buf: []u8, names: Names) Admission![]const u8 {
            var out = Io.Writer.fixed(buf);
            for (names, 0..) |path, i| {
                if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null)
                    return error.InvalidPath;
                if (i != 0) out.writeByte(0) catch return error.Limit;
                out.writeAll(path) catch return error.Limit;
            }
            return out.buffered();
        }
    };

    /// Scripts run on the view's private files, with its file grants, fuel and memory.
    pub const Shell = struct {
        link: Link,

        /// Unknown commands wait for the host. The caller owns the cell.
        pub fn spawn(self: Shell, source: []const u8, options: ScriptOptions) Error!Cell {
            return Cell.spawnScript(try self.link.interpreter(.sh), source, options);
        }

        /// Recover a shell wait without running the script or any command.
        pub fn restoreCheckpoint(self: Shell, bytes: []const u8, replies: []const Cell.Delivery) Error!Cell {
            return Checkpoint.restore(try self.link.interpreter(.sh), bytes, replies);
        }

        pub const ScriptError = Admission || error{Syntax};
        /// A finished script. Both streams borrow from the result until deinit.
        pub const Result = sdk_python.Execution;

        /// A cell that runs `source` as `exec` does, for a host that runs the cell's work
        /// itself: a load once a lazy file's answers land. Null when no mount can wait, and
        /// `exec` then finishes at once. The caller owns the cell.
        pub fn start(self: Shell, source: []const u8) Admission!?Cell {
            return self.link.waiting(.sh, .{ .source = source, .exec = true });
        }

        /// Run `source` to its end as `sh -c` runs it. A failed command, an unknown one and
        /// a denied path end with bash's message and status, as bash 5.3 reports them.
        /// A read of an unloaded file of a lazy mount waits until its answers land, and the
        /// run continues without repeating a file operation. Otherwise the owner's lock is
        /// released between slices of steps, so `close` ends a long run with `error.Closed`.
        pub fn exec(self: Shell, source: []const u8) ScriptError!Result {
            if (try self.start(source)) |started| {
                var cell = started;
                defer cell.deinit();
                return finished(self.link.branch().shared.allocator, &cell);
            }
            return self.run(source);
        }

        /// Run `source` at once with no journal, as `exec` does when `start` returns null. A
        /// read of an unloaded lazy file fails with an I/O error.
        pub fn run(self: Shell, source: []const u8) ScriptError!Result {
            var stepping = try self.begin(source);
            defer stepping.deinit();
            return stepping.finish();
        }

        /// A run of `source` as `run` runs it, which the caller steps one slice at a time.
        /// The caller owns it.
        pub fn begin(self: Shell, source: []const u8) Admission!Stepping {
            return self.beginWith(source, null);
        }

        // A guest's nested script borrows from its cell, which `caller` names.
        fn beginWith(self: Shell, source: []const u8, caller: ?Caller) Admission!Stepping {
            const b = self.link.branch();
            const owner = b.shared;
            owner.mutex.lockUncancelable(owner.io);
            defer owner.mutex.unlock(owner.io);
            if (!self.link.valid()) return error.Closed;
            const p = b.policy.?;
            if (p.closedLocked()) return error.Closed;
            if (!contains(p.grants.languages, "sh")) return error.Denied;
            return Stepping.start(self.link, .sh, .{ .source = source }, caller);
        }

        /// Reports each command `source` can run on this view, without running any. Each
        /// entry names what runs it: a builtin, a function, a utility, a registered tool, the
        /// host (`unknown`) or only a run (`dynamic`, with its reason). It also reports
        /// whether the utility takes its options and whether the grants allow each path and
        /// URL. `spawn` and `exec` give the same verdicts. An `unknown` command goes to the
        /// host in `spawn` and fails with status 127 in `exec`. The caller owns the inspection
        /// and deinits it before the runtime.
        pub fn inspect(self: Shell, source: []const u8, options: Inspect) Admission!Inspection {
            const b = self.link.branch();
            const owner = b.shared;
            owner.mutex.lockUncancelable(owner.io);
            defer owner.mutex.unlock(owner.io);
            if (!self.link.valid()) return error.Closed;
            const p = b.policy.?;
            if (p.closedLocked()) return error.Closed;
            if (!contains(p.grants.languages, "sh")) return error.Denied;
            // `exec` leaves no command to the host, so it takes no list. Without a list, an
            // unknown command stays unknown, whoever answers it.
            const left = options.host_commands;
            if (left.len > script.max_host_commands) return error.Unsupported;
            if (options.exec and left.len != 0) return error.Unsupported;
            const files = p.files and owner.tree != null;
            const limits = p.grants.limits;
            var job: Runtime.Job = .{ .shared = owner, .policy = p };
            const py = sdk_python.available and contains(p.grants.languages, "py");
            var scratch = Arena.init(owner.allocator);
            defer scratch.deinit();
            const inspection = try shell.inspect(owner.allocator, .{
                .argv = &.{ "-c", "" },
                .env = try p.exported(scratch.allocator()),
                .tree = if (files) &owner.tree.? else null,
                .access = p.access,
                .hidden = left,
                .fuel = limits.fuel,
                .memory = limits.memory_bytes,
            }, source, .{
                .context = &job,
                .registered = registered,
                .url = granted,
                .python = py,
            });
            assert(job.policy == p);
            return inspection;
        }

        /// Which entry point runs the script.
        pub const Inspect = struct {
            /// Whether `exec` runs the script, where an `unknown` command fails with status
            /// 127. The verdicts are the same either way.
            exec: bool = false,
            /// The commands `ScriptOptions.host_commands` lists for the run, which report as
            /// `unknown`. `exec` takes none, and refuses them with `error.Unsupported`.
            host_commands: []const []const u8 = &.{},
        };

        /// What `inspect` reports, with the memory that holds it. `report.write` writes the
        /// C ABI's JSON.
        pub const Inspection = shell.Inspection;

        /// Whether the runtime answers the tool `name` on the view.
        fn registered(context: ?*anyopaque, name: []const u8) bool {
            const job: *Runtime.Job = @ptrCast(@alignCast(context.?));
            assert(name.len > 0);
            return job.shared.answers(job.policy, name);
        }

        /// Whether the view's network grant names the host of `url`.
        fn granted(context: ?*anyopaque, url: []const u8) bool {
            const job: *Runtime.Job = @ptrCast(@alignCast(context.?));
            assert(url.len > 0);
            return net.granted(url, job.policy.grants.net);
        }
    };

    /// What answers a script's calls (`script.Pass`).
    const ScriptCalls = struct {
        issue: @FieldType(script.Pass, "issue"),
        record: @FieldType(script.Pass, "record"),
        registered: @FieldType(script.Pass, "registered"),
        interrupted: @FieldType(script.Pass, "interrupted"),
    };

    /// A shell or Python run that calls no tool, which runs one slice per `step`. Each slice
    /// holds the owner's lock, and a close or revocation between slices ends the run with
    /// `error.Closed`, so a guest that never ends never holds the host.
    pub const Stepping = struct {
        link: Link,
        live: *script.Live,
        /// Holds the run's variables.
        arena: Arena,
        budget: Budget,

        /// The fuel, memory and level a run takes, and the loan they came from, if any.
        const Budget = struct {
            fuel: u64,
            memory: u32,
            depth: u8 = 0,
            lender: ?Lender = null,
            loan: backend.Cell.Loan = .{ .fuel = 0, .memory = 0 },

            // Repays the loan once the run has `left` fuel.
            fn close(self: Budget, left: u64) void {
                assert(left <= self.fuel);
                const from = self.lender orelse return;
                assert(self.fuel == self.loan.fuel);
                from.close(self.loan, self.fuel - left);
            }
        };

        // No tool answers, so no call leaves the script and nothing journals it.
        const none = struct {
            fn issue(_: *anyopaque, _: script.Kind, _: []const u8, _: []const u8) script.Error!?script.Reply {
                unreachable;
            }

            fn record(_: *anyopaque, _: script.Reply) script.Error!void {
                unreachable;
            }

            fn registered(_: *anyopaque, _: []const u8) bool {
                return false;
            }

            fn interrupted(_: *anyopaque) bool {
                return false;
            }

            const calls: ScriptCalls = .{
                .issue = issue,
                .record = record,
                .registered = registered,
                .interrupted = interrupted,
            };
        };

        // The caller holds the owner's lock and checked the view's grants.
        fn start(link: Link, lang: script.Language, input: script.Request, caller: ?Caller) Admission!Stepping {
            const p = link.branch().policy.?;
            const owner = p.shared;
            const budget = try p.scriptBudget(caller, false);
            errdefer budget.close(budget.fuel);
            var arena = Arena.init(owner.allocator);
            errdefer arena.deinit();
            const pass = try p.scriptPass(arena.allocator(), budget, owner, none.calls);
            const running = try p.startLive(lang, input, pass);
            return .{ .link = link, .live = running, .arena = arena, .budget = budget };
        }

        /// Runs one slice. Returns the result at the end, or null when the slice ran out.
        /// The caller owns the result.
        pub fn step(self: *Stepping) Admission!?Shell.Result {
            const b = self.link.branch();
            const owner = b.shared;
            owner.mutex.lockUncancelable(owner.io);
            defer owner.mutex.unlock(owner.io);
            if (!self.link.valid()) return error.Closed;
            if (b.policy.?.closedLocked()) return error.Closed;
            switch (try self.live.step()) {
                .sliced => return null,
                .waiting => unreachable,
                .ended => {},
            }
            try CellContext.commit(owner);
            return try self.live.finish();
        }

        /// Steps to the end, releasing the owner's lock between slices.
        pub fn finish(self: *Stepping) Admission!Shell.Result {
            while (true) {
                if (try self.step()) |execution| return execution;
                // A revocation or close waiting on the lock would otherwise wait out the loan.
                self.link.branch().shared.letStop();
            }
        }

        /// Frees the run, ended or not, and repays its loan with the fuel it left.
        pub fn deinit(self: *Stepping) void {
            self.budget.close(self.live.fuelLeft());
            self.live.destroy();
            self.arena.deinit();
            self.* = undefined;
        }
    };

    /// Copies both streams into one buffer the result owns.
    fn ownStreams(gpa: Allocator, streams: script.Streams) error{OutOfMemory}!sdk_python.Execution {
        // A raw allocation skips the fill that the copy below would overwrite.
        const total = streams.stdout.len + streams.stderr.len;
        const raw = if (total == 0) null else gpa.rawAlloc(total, .@"1", @returnAddress());
        if (total > 0 and raw == null) return error.OutOfMemory;
        const bytes: []u8 = if (raw) |ptr| ptr[0..total] else &.{};
        @memcpy(bytes[0..streams.stdout.len], streams.stdout);
        @memcpy(bytes[streams.stdout.len..], streams.stderr);
        assert(bytes.len >= streams.stdout.len);
        return .{
            .exit_code = streams.status,
            .stdout = bytes[0..streams.stdout.len],
            .stderr = bytes[streams.stdout.len..],
            .bytes = bytes,
            .allocator = gpa,
        };
    }

    /// Runs an `exec` cell to its end. Its calls are loads and the runtime's own tools, which
    /// the loop runs.
    fn finished(gpa: Allocator, cell: *Cell) Admission!sdk_python.Execution {
        const state = cell.next() catch |err| return switch (err) {
            error.Canceled => error.Closed,
            error.Unanswered => error.Unsupported,
            else => |failure| failure,
        };
        if (state != null) return error.Unsupported;
        return ownStreams(gpa, cell.streams orelse return cell.refusal());
    }

    /// Sources run on the view's private files, with its file grants, fuel and memory.
    pub const Python = struct {
        link: Link,

        /// Python calls tools by name and exchanges text. Before any guest code runs, a source
        /// whose imports name a module the machine lacks, such as `numpy`, yields the whole
        /// script as `py.command` with `source`, `argv`, `stdin`, `cwd` and `modules`. The
        /// reply `{status, stdout, stderr}` becomes the result. A rejection runs the source in
        /// the cell, which then raises ModuleNotFoundError. The caller owns the cell.
        pub fn spawn(self: Python, source: []const u8, options: ScriptOptions) Error!Cell {
            return Cell.spawnScript(try self.link.interpreter(.py), source, options);
        }

        /// Recover a Python wait without running the script or any tool.
        pub fn restoreCheckpoint(self: Python, bytes: []const u8, replies: []const Cell.Delivery) Error!Cell {
            return Checkpoint.restore(try self.link.interpreter(.py), bytes, replies);
        }

        pub const Input = struct {
            /// The bytes `sys.stdin` reads.
            stdin: []const u8 = "",
            /// `sys.argv` after `-c`, at most 15 entries. More refuse with `error.Unsupported`.
            argv: []const []const u8 = &.{},
        };
        /// A finished run. Both streams borrow from the result until deinit.
        pub const Result = sdk_python.Execution;

        /// A cell that runs `source` as `exec` does, as `Shell.start` describes. The caller
        /// owns the cell.
        pub fn start(self: Python, source: []const u8, options: Input) Admission!?Cell {
            if (options.argv.len > sdk_python.max_argv) return error.Unsupported;
            return self.link.waiting(.py, .{
                .source = source,
                .stdin = options.stdin,
                .argv = options.argv,
                .exec = true,
            });
        }

        /// Run `source` to its end as `python -c` runs it. An uncaught exception prints its
        /// traceback to stderr and ends with status 1. A read of an unloaded file of a lazy
        /// mount waits as `Shell.exec` describes. Otherwise the owner's lock is released
        /// between slices of fuel, so `close` ends a long run with `error.Closed`.
        pub fn exec(self: Python, source: []const u8, options: Input) Admission!Result {
            if (try self.start(source, options)) |started| {
                var cell = started;
                defer cell.deinit();
                return finished(self.link.branch().shared.allocator, &cell);
            }
            return self.run(source, options);
        }

        /// Run `source` at once with no journal, as `Shell.run` describes.
        pub fn run(self: Python, source: []const u8, options: Input) Admission!Result {
            var stepping = try self.begin(source, options);
            defer stepping.deinit();
            return stepping.finish();
        }

        /// A run of `source` as `run` runs it, which the caller steps one slice at a time.
        /// More than `sdk_python.max_argv` arguments refuse with `error.Unsupported`. The
        /// caller owns it.
        pub fn begin(self: Python, source: []const u8, options: Input) Admission!Stepping {
            return self.beginWith(source, options, null);
        }

        // A guest's nested script borrows from its cell, which `caller` names.
        fn beginWith(self: Python, source: []const u8, options: Input, caller: ?Caller) Admission!Stepping {
            if (options.argv.len > sdk_python.max_argv) return error.Unsupported;
            if (comptime !sdk_python.available) return error.Unsupported;
            const b = self.link.branch();
            const owner = b.shared;
            owner.mutex.lockUncancelable(owner.io);
            defer owner.mutex.unlock(owner.io);
            if (!self.link.valid()) return error.Closed;
            const p = b.policy.?;
            if (p.closedLocked()) return error.Closed;
            if (!contains(p.grants.languages, "py")) return error.Denied;
            return Stepping.start(self.link, .py, .{
                .source = source,
                .stdin = options.stdin,
                .argv = options.argv,
            }, caller);
        }
    };

    /// Paths borrow from the owner until deinit. Read bytes borrow from the caller's buffer.
    pub const Files = struct {
        view: Link,
        /// Charges each operation to the enclosing run's calls. Only a handler's view sets it.
        metered: bool = false,
        /// Nanoseconds that replace the runtime's clock for this view's writes. Node `fs` in
        /// a cell sets the cell's own clock, which a deterministic cell repeats on replay.
        time: ?i64 = null,
        /// The operation ID that each change this view sends a backend carries, as
        /// `Filesystem.Backend.operation` receives it. A guest's `fs` call sets its call's
        /// ID, and Node `fs` in a cell sets the cell's scope and the change's number.
        operation: []const u8 = "",
        pub const Version = struct { machine: [16]u8, revision: u32 };

        /// Run one call in the guest's JSON form, such as `stat` with `{"path":"a"}`, and write
        /// the guest's reply. Hosts without Zig types, such as the C ABI, use it.
        pub fn guestCall(self: Files, gpa: Allocator, name: []const u8, input: []const u8, out: *Io.Writer) !void {
            const op = std.meta.stringToEnum(guest.Action, name) orelse return error.Unsupported;
            var arena = Arena.init(gpa);
            defer arena.deinit();
            const dispatcher: guest = .{ .files = self, .scratch = arena.allocator(), .size = volume.max_file };
            try dispatcher.dispatch(op, input, out);
        }

        /// Run one call as `guestCall` does, but write each commit with its paths and version,
        /// including a write's, in the TypeScript SDK's `Commit` shape.
        pub fn hostCall(self: Files, gpa: Allocator, name: []const u8, input: []const u8, out: *Io.Writer) !void {
            const op = std.meta.stringToEnum(guest.Action, name) orelse return error.Unsupported;
            var arena = Arena.init(gpa);
            defer arena.deinit();
            const dispatcher: guest = .{ .files = self, .scratch = arena.allocator(), .size = volume.max_file, .host = true };
            try dispatcher.dispatch(op, input, out);
        }

        /// Run `writeFile` or `appendFile` with `data` as the bytes, or `readFile` with the raw
        /// bytes as the reply, as `hostCall` does. No byte crosses as JSON.
        pub fn hostBytes(self: Files, gpa: Allocator, name: []const u8, input: []const u8, data: []const u8, out: *Io.Writer) !void {
            const op = std.meta.stringToEnum(guest.Action, name) orelse return error.Unsupported;
            switch (op) {
                .writeFile, .appendFile => {},
                .readFile => if (data.len != 0) return error.Unsupported,
                else => return error.Unsupported,
            }
            var arena = Arena.init(gpa);
            defer arena.deinit();
            const dispatcher: guest = .{
                .files = self,
                .scratch = arena.allocator(),
                .size = volume.max_file,
                .host = true,
                .binary = true,
                .payload = data,
            };
            try dispatcher.dispatch(op, input, out);
        }
        /// A host's binary `readFile`, as `hostBytes` reads it, in one allocation of `gpa` that
        /// the caller frees with `rawFree`.
        pub fn hostRead(self: Files, gpa: Allocator, input: []const u8) ![]u8 {
            var arena = Arena.init(gpa);
            defer arena.deinit();
            const dispatcher: guest = .{
                .files = self,
                .scratch = arena.allocator(),
                .size = volume.max_file,
                .host = true,
                .binary = true,
            };
            return dispatcher.readOwned(gpa, input);
        }
        pub const File = struct {
            path: []const u8,
            version: Version,
            start_byte: u32,
            end_byte: u32,
            whole: bool,
        };
        pub const Text = struct {
            file: File,
            text: []const u8,
            start_line: u32,
            line_count: u32,
            truncated: bool = false,
        };
        pub const Commit = union(enum) {
            committed: struct { paths: [1][]const u8, version: Version },
            conflict,
            no_match,
            ambiguous,
        };
        pub const Read = struct { path: []const u8, offset: u64 = 0, buffer: []u8 };
        pub const Lines = struct {
            path: []const u8,
            start_line: u32 = 1,
            line_count: u32 = std.math.maxInt(u32),
            buffer: []u8,
        };
        pub const Write = struct {
            path: []const u8,
            data: []const u8,
            mode: enum { create, replace, upsert } = .upsert,
        };
        pub const WriteText = struct {
            target: union(enum) { path: []const u8, file: File },
            text: []const u8,
        };
        pub const Edit = struct {
            file: File,
            request: ?volume.storage.Request = null,
            old_text: []const u8,
            new_text: []const u8,
            replace_all: bool = false,
        };

        fn call(self: *const Files, request: volume.Request, retry: ?volume.storage.Request) Admission!volume.Reply {
            const b = self.view.branch();
            const owner = b.shared;
            owner.mutex.lockUncancelable(owner.io);
            defer owner.mutex.unlock(owner.io);
            if (!self.view.valid()) return error.Closed;
            const p = b.policy.?;
            if (p.closedLocked()) return error.Closed;
            if (!p.files) return error.Denied;
            if (self.metered) {
                // A handler's file operations share the run's calls, as nested actions do.
                const meter = p.meter orelse return error.Limit;
                if (p.depth >= 16 or meter.calls == max_pending) return error.Limit;
                meter.calls += 1;
                assert(meter.calls <= max_pending);
            }
            var stamped = request;
            // A read stamps nothing, so it skips the host's clock. A null time keeps the
            // volume's last one, and a store still receives a time for every request.
            const reads = switch (request.op) {
                .read, .text, .stat, .list, .glob, .readlink => true,
                else => false,
            };
            stamped.time = self.time orelse
                if (reads and owner.stored == null) null else owner.fileTime();
            stamped.operation = self.operation;
            if (owner.stored) |store| return store.apply(&owner.tree.?, p.access, stamped, retry);
            if (retry != null) return error.Unsupported;
            return owner.tree.?.apply(p.access, stamped);
        }

        /// One read-only mount's edits, from `changes` or for `apply`.
        pub const Changes = volume.overlay.Overlay.Changes;

        /// The edits to the read-only backend at `mount`, which the runtime keeps in its
        /// private tree. The arena owns the result. A path that names no read-only mount fails
        /// with `NotFound`, and a view without a read grant on it with `Denied`.
        pub fn changes(self: *const Files, arena: Allocator, mount: []const u8) Admission!Changes {
            const b = self.view.branch();
            const owner = b.shared;
            owner.mutex.lockUncancelable(owner.io);
            defer owner.mutex.unlock(owner.io);
            const overlay = try self.overlayOf(mount, .stat);
            const result = overlay.changes(arena);
            attempted(overlay, if (result) |_| false else |err| err == error.Pending);
            return result;
        }

        /// One Hand's edits and the record of the mount it started from.
        pub const Apply = struct {
            /// The Hand's `changes`, read from its own runtime.
            changes: Changes,
            /// The record the Hand started from, as `changes` returned it here.
            base: Changes,
        };

        /// The outcome of `apply`. The arena owns every slice.
        pub const Applied = struct {
            status: enum { committed, conflict },
            /// The paths that changed, or the paths that both sides changed differently.
            /// A conflict over the backend's revision lists none.
            paths: []const []const u8,
            /// The backend's revision, as `changes` reports it.
            version: ?[]const u8,
        };

        /// Apply a Hand's edits to the read-only mount at `mount` against the base it started
        /// from, all or none. A path the Hand left as the base showed keeps this runtime's
        /// newer edit. A path both sides changed differently, or a backend revision that
        /// differs from either record's, returns a conflict and changes nothing. A store
        /// commits every change at once. The backend never changes. A view without a write
        /// grant on the mount fails with `Denied`, and a path that is not absolute and
        /// canonical with `InvalidPath`.
        pub fn apply(self: *const Files, arena: Allocator, mount: []const u8, edits: Apply) Admission!Applied {
            const b = self.view.branch();
            const owner = b.shared;
            owner.mutex.lockUncancelable(owner.io);
            defer owner.mutex.unlock(owner.io);
            const overlay = try self.overlayOf(mount, .mkdir);
            const merged = overlay.merge(arena, edits.changes, edits.base) catch |err| {
                attempted(overlay, err == error.Pending);
                return err;
            };
            if (merged.moved or merged.conflicts.len != 0) {
                attempted(overlay, false);
                return .{ .status = .conflict, .paths = merged.conflicts, .version = merged.version };
            }
            const before = owner.revision();
            const note = try volume.overlay.Overlay.fingerprint(arena, edits.changes, edits.base);
            // An apply with nothing to change publishes nothing, so a repeated apply keeps the
            // record of the one before it.
            if (merged.changed.len == 0) attempted(overlay, false) else {
                const result = overlay.applyMerged(edits.changes, merged.changed, &note);
                attempted(overlay, if (result) |_| false else |err| err == error.Pending);
                try result;
            }
            const applied: Applied = .{ .status = .committed, .paths = merged.changed, .version = merged.version };
            // Only the sole driver of this view can adopt a Hand edit it started from.
            // An unrelated write must still invalidate the checkpoint.
            if (owner.active.first != owner.active.last) return applied;
            if (owner.active.first) |node| {
                const run: *Job = @alignCast(@fieldParentPtr("node", node));
                if (run.policy != b.policy or run.recovery_revision != before) return applied;
                // A restore over a landed apply resumes only once the same apply repeats.
                if (run.landed) |landed| {
                    if (!std.mem.eql(u8, &landed, &note)) return applied;
                    run.landed = null;
                }
                run.recovery_revision = owner.revision();
            }
            return applied;
        }

        /// Runs each read-only mount's `prepare`, so a repository pins its commit, loads its
        /// file list and loads its preloaded files. A mount whose host answers later fails
        /// with `Pending`, and a retry once the answers land continues where it stopped.
        pub fn prepare(self: *const Files) Admission!void {
            const owner = self.view.branch().shared;
            owner.mutex.lockUncancelable(owner.io);
            defer owner.mutex.unlock(owner.io);
            for (owner.overlays.items) |item| {
                const lower = item.overlay.lower;
                const hook = lower.prepare orelse continue;
                const result = hook(lower.context);
                attempted(item.overlay, if (result) |_| false else |err| err == error.Pending);
                try result;
            }
        }

        /// Claims the live mount at `mount` for this view, which fences every earlier session
        /// of it. A path that names no live mount fails with `NotFound`, and a view without a
        /// read grant on it or the fs tool with `Denied`. A worker that answers later fails
        /// with `Pending`, and a retry once the answer lands continues where it stopped.
        pub fn claim(self: *const Files, mount: []const u8) live.Error!LiveSession {
            const owner = self.view.branch().shared;
            owner.mutex.lockUncancelable(owner.io);
            defer owner.mutex.unlock(owner.io);
            const index: u32 = for (owner.lives.items, 0..) |item, i| {
                if (std.mem.eql(u8, item.path, mount)) break @intCast(i);
            } else return error.NotFound;
            const item = &owner.lives.items[index];
            var scratch: Arena = .init(owner.allocator);
            defer scratch.deinit();
            const result = live.claim(self.gate(), item.path, &item.live, &item.state, scratch.allocator());
            if (item.live.worker.attempt) |hook| hook(item.live.worker.context, if (result) |_| false else |err| err == error.Pending);
            return .{ .files = self.*, .index = index, .epoch = try result };
        }

        /// One claim of a live mount. A later claim of the same mount fences it, and closing
        /// or revoking its view ends it.
        pub const LiveSession = struct {
            files: Files,
            index: u32,
            epoch: u32,

            /// Runs one effect. The reply's bytes live in `arena`. A request whose ID the worker
            /// saved returns the saved reply, even after the file changed.
            pub fn execute(self: LiveSession, arena: Allocator, request: live.Request) live.Error!live.Reply {
                const replies = try self.bulk(arena, &.{request});
                return replies[0];
            }

            /// Runs each effect in order and stops at the first failure. After an interruption,
            /// run the same list with the same IDs: the saved prefix replays. A worker that
            /// answers later fails the call with `Pending`, and the same call retried once the
            /// answers land replays the answers it already has.
            pub fn bulk(self: LiveSession, arena: Allocator, requests: []const live.Request) live.Error![]live.Reply {
                const owner = self.files.view.branch().shared;
                owner.mutex.lockUncancelable(owner.io);
                defer owner.mutex.unlock(owner.io);
                const item = &owner.lives.items[self.index];
                const result = self.run(arena, item, requests);
                if (item.live.worker.attempt) |hook| hook(item.live.worker.context, if (result) |_| false else |err| err == error.Pending);
                return result;
            }

            fn run(self: LiveSession, arena: Allocator, item: *Shared.Lived, requests: []const live.Request) live.Error![]live.Reply {
                const replies = try arena.alloc(live.Reply, requests.len);
                for (requests, replies) |request, *reply| {
                    reply.* = try live.execute(self.files.gate(), item.path, &item.live, &item.state, self.epoch, arena, request);
                }
                return replies;
            }
        };

        // The view's rights on a path, checked with the owner's lock held.
        fn gate(self: *const Files) live.Gate {
            const Check = struct {
                fn check(context: *anyopaque, path: []const u8) live.Error!volume.live.Rights {
                    const files: *const Files = @ptrCast(@alignCast(context));
                    if (!files.view.valid()) return error.Closed;
                    const p = files.view.branch().policy.?;
                    if (p.closedLocked()) return error.Closed;
                    if (!p.files) return error.Denied;
                    return .{ .read = volume.allows(p.access.read, path), .write = volume.allows(p.access.write, path) };
                }
            };
            return .{ .context = @constCast(self), .check = Check.check };
        }

        // A call outside the volume ends the backend's operation as a volume call would.
        fn attempted(overlay: *volume.overlay.Overlay, pending: bool) void {
            if (overlay.lower.attempt) |hook| hook(overlay.lower.context, pending);
        }

        // The overlay at `mount`, once the grant that `op` checks on the mount point allows it.
        fn overlayOf(
            self: *const Files,
            mount: []const u8,
            op: volume.Operation,
        ) Admission!*volume.overlay.Overlay {
            const b = self.view.branch();
            const owner = b.shared;
            if (!self.view.valid()) return error.Closed;
            const p = b.policy.?;
            if (p.closedLocked()) return error.Closed;
            if (!p.files) return error.Denied;
            const found = for (owner.overlays.items) |item| {
                if (std.mem.eql(u8, item.path, mount)) break item.overlay;
            } else return error.NotFound;
            _ = try owner.tree.?.apply(p.access, .{ .op = op, .path = mount, .whole = true });
            return found;
        }

        /// Read at most buffer.len bytes. A range past EOF returns an empty slice.
        pub fn readFile(self: *const Files, options: Read) Admission![]const u8 {
            const reply = try self.call(.{
                .op = .read,
                .path = options.path,
                .start = @intCast(@min(options.offset, volume.max_file)),
                .end = @intCast(@min(options.buffer.len, volume.max_file)),
                .output = .{ .buffer = options.buffer },
            }, null);
            return reply.data;
        }

        /// A host's allocation that a read fills: the core asks once for the exact length.
        pub const Reserve = volume.Reserve;
        pub const Sink = volume.Output;
        pub const Runs = volume.Runs;
        pub const Window = struct {
            path: []const u8,
            offset: u64 = 0,
            length: u32 = std.math.maxInt(u32),
            /// The host's reservation, or bytes borrowed from the volume until its next call.
            output: Sink = .borrow,
        };

        /// Read at most `length` bytes from `offset` into `output`. A host that holds borrowed
        /// bytes past the call must make no other call on the runtime first.
        pub fn readWindow(self: *const Files, options: Window) Admission![]const u8 {
            assert(options.output != .buffer);
            const reply = try self.call(.{
                .op = .read,
                .path = options.path,
                .start = @intCast(@min(options.offset, volume.max_file)),
                .end = @min(options.length, volume.max_file),
                .output = options.output,
            }, null);
            assert(reply.data.len <= options.length);
            return reply.data;
        }

        /// A directory's names in byte order, each after a zero byte but the first, in
        /// `output` as `readWindow` returns bytes.
        pub fn names(self: *const Files, path: []const u8, output: Sink) Admission![]const u8 {
            assert(output != .buffer);
            const reply = try self.call(.{ .op = .list, .path = path, .output = output }, null);
            assert(reply.count == 0 or reply.data.len >= reply.count);
            return reply.data;
        }

        /// Refuse the entire window if the caller's buffer is too small.
        pub fn readText(self: *const Files, options: Lines) Admission!Text {
            const reply = try self.call(.{
                .op = .text,
                .path = options.path,
                .start = options.start_line,
                .end = options.line_count,
                .output = .{ .buffer = options.buffer },
            }, null);
            return .{
                .file = .{
                    .path = reply.path,
                    .version = .{
                        .machine = self.view.branch().shared.machine(),
                        .revision = reply.revision,
                    },
                    .start_byte = reply.start,
                    .end_byte = reply.start + @as(u32, @intCast(reply.data.len)),
                    .whole = reply.whole,
                },
                .text = reply.data,
                .start_line = options.start_line,
                .line_count = reply.count,
            };
        }

        fn change(self: *const Files, input: volume.Request, file: ?File, retry: ?volume.storage.Request) Admission!Commit {
            const identity = self.view.branch().shared.machine();
            var request = input;
            if (file) |f| {
                if (std.mem.eql(u8, &identity, &f.version.machine))
                    request.revision = f.version.revision;
                request.start = f.start_byte;
                request.end = f.end_byte;
                request.whole = f.whole;
            }
            const reply = try self.call(request, retry);
            return switch (reply.status) {
                .ok => .{ .committed = .{
                    .paths = .{reply.path},
                    .version = .{ .machine = identity, .revision = reply.revision },
                } },
                .conflict => .conflict,
                .no_match => .no_match,
                .ambiguous => .ambiguous,
            };
        }

        pub fn appendFile(self: *const Files, options: Seed) Admission!Commit {
            return self.change(.{ .op = .append, .path = options.path, .a = options.data }, null, null);
        }

        /// Bytes the host copies into the volume's pages: `copy(dest, start, len)`.
        pub const Upload = volume.Upload;
        pub const WriteUpload = struct {
            path: []const u8,
            upload: Upload,
            mode: enum { create, replace, upsert } = .upsert,
        };

        /// Writes as `writeFile` does, with bytes the upload copies straight into
        /// the volume's pages. Only a Wasm host without a store calls it, since a store records
        /// the bytes themselves.
        pub fn writeUpload(self: *const Files, options: WriteUpload) Admission!Commit {
            if (self.view.branch().shared.stored != null) return error.Unsupported;
            var request: volume.Request = .{ .op = switch (options.mode) {
                .create => .put,
                .replace => .overwrite,
                .upsert => .upsert,
            }, .path = options.path };
            request.upload = options.upload;
            assert(request.a.len == 0);
            return self.change(request, null, null);
        }

        pub fn writeFile(self: *const Files, options: Write) Admission!Commit {
            return self.change(.{
                .op = switch (options.mode) {
                    .create => .put,
                    .replace => .overwrite,
                    .upsert => .upsert,
                },
                .path = options.path,
                .a = options.data,
            }, null, null);
        }

        pub const Path = struct { path: []const u8 };
        /// Node's `Stats` fields. Times are milliseconds since the Unix epoch.
        pub const Stat = struct {
            size: u32,
            type: enum { file, directory, symlink },
            /// The `st_mode` type and permission bits, such as `0o100644`.
            mode: u32,
            nlink: u32,
            uid: u32,
            gid: u32,
            atime_ms: f64,
            mtime_ms: f64,
            ctime_ms: f64,
            birthtime_ms: f64,
        };
        pub const Chmod = struct { path: []const u8, mode: u32 };
        pub const Chown = struct { path: []const u8, uid: u32, gid: u32 };
        pub const Utimes = struct { path: []const u8, atime_ms: f64, mtime_ms: f64 };
        /// Node's `symlink(target, path)`: `path` names the new link.
        pub const Symlink = struct { target: []const u8, path: []const u8 };
        pub const Readlink = struct { path: []const u8, buffer: []u8 };
        /// Node's `link(existingPath, newPath)`: `dest` names the new hard link.
        pub const HardLink = struct { path: []const u8, dest: []const u8 };
        pub const List = struct { path: []const u8, buffer: []u8 };
        pub const NamesIterator = std.mem.TokenIterator(u8, .scalar);
        pub const Directory = struct { path: []const u8, recursive: bool = false };
        pub const Remove = struct {
            path: []const u8,
            recursive: bool = false,
            force: bool = false,
        };
        pub const Rename = struct { path: []const u8, dest: []const u8 };
        pub const CopyFile = struct { path: []const u8, dest: []const u8, exclusive: bool = false };
        pub const Copy = struct {
            path: []const u8,
            dest: []const u8,
            recursive: bool = false,
            force: bool = true,
        };
        pub const Truncate = struct { path: []const u8, length: u32 = 0 };

        /// Follow every symbolic link in the path.
        pub fn stat(self: *const Files, options: Path) Admission!Stat {
            return statOf(try self.call(.{ .op = .stat, .path = options.path }, null));
        }

        /// Describe a final symbolic link itself.
        pub fn lstat(self: *const Files, options: Path) Admission!Stat {
            return statOf(try self.call(.{ .op = .lstat, .path = options.path }, null));
        }

        fn statOf(reply: volume.Reply) Stat {
            const kind = reply.meta.mode & volume.mode_type;
            assert(kind != 0);
            assert(reply.whole == (kind == volume.mode_directory));
            return .{
                .size = reply.count,
                .type = if (reply.whole) .directory else if (kind == volume.mode_link) .symlink else .file,
                .mode = reply.meta.mode,
                .nlink = reply.meta.nlink,
                .uid = reply.meta.uid,
                .gid = reply.meta.gid,
                .atime_ms = volume.milliseconds(reply.meta.atime),
                .mtime_ms = volume.milliseconds(reply.meta.mtime),
                .ctime_ms = volume.milliseconds(reply.meta.ctime),
                .birthtime_ms = volume.milliseconds(reply.meta.birthtime),
            };
        }

        /// Replace the permission bits and keep the type bits.
        pub fn chmod(self: *const Files, options: Chmod) Admission!void {
            _ = try self.call(.{ .op = .chmod, .path = options.path, .start = options.mode }, null);
        }

        /// Store the owner and group. The volume enforces no ownership.
        pub fn chown(self: *const Files, options: Chown) Admission!void {
            _ = try self.call(.{
                .op = .chown,
                .path = options.path,
                .start = options.uid,
                .end = options.gid,
            }, null);
        }

        pub fn utimes(self: *const Files, options: Utimes) Admission!void {
            _ = try self.call(.{
                .op = .utimes,
                .path = options.path,
                .atime = volume.nanoseconds(options.atime_ms),
                .mtime = volume.nanoseconds(options.mtime_ms),
            }, null);
        }

        /// Node's `lutimes`: a final symbolic link takes the times itself.
        pub fn lutimes(self: *const Files, options: Utimes) Admission!void {
            _ = try self.call(.{
                .op = .utimes,
                .path = options.path,
                .whole = true,
                .atime = volume.nanoseconds(options.atime_ms),
                .mtime = volume.nanoseconds(options.mtime_ms),
            }, null);
        }

        /// Resolution checks the grants of the target, never those of the link.
        pub fn symlink(self: *const Files, options: Symlink) Admission!void {
            _ = try self.call(.{ .op = .symlink, .path = options.path, .a = options.target }, null);
        }

        /// Copy the link's target into the caller's buffer.
        pub fn readlink(self: *const Files, options: Readlink) Admission![]const u8 {
            return (try self.call(.{
                .op = .readlink,
                .path = options.path,
                .output = .{ .buffer = options.buffer },
            }, null)).data;
        }

        /// Both names share the file's bytes and metadata.
        pub fn link(self: *const Files, options: HardLink) Admission!void {
            _ = try self.call(.{ .op = .link, .path = options.path, .a = options.dest }, null);
        }

        pub fn access(self: *const Files, options: Path) Admission!void {
            _ = try self.stat(options);
        }

        /// The volume owns the absolute name until teardown.
        pub fn realpath(self: *const Files, options: Path) Admission![]const u8 {
            return (try self.call(.{ .op = .stat, .path = options.path }, null)).path;
        }

        /// The volume owns the absolute name until teardown. Pass the prefix in path.
        pub fn mkdtemp(self: *const Files, options: Path) Admission![]const u8 {
            return (try self.call(.{ .op = .mkdtemp, .path = options.path }, null)).path;
        }

        /// Return sorted child names in the caller's buffer.
        pub fn readdir(self: *const Files, options: List) Admission!NamesIterator {
            return self.enumerate(options, .list);
        }

        pub const Dirent = struct { name: []const u8, type: @FieldType(Stat, "type") };
        pub const Dirents = struct {
            files: Files,
            path: []const u8,
            names: NamesIterator,

            /// The caller's buffer owns each name. A concurrent removal can fail stat.
            pub fn next(self: *Dirents) Admission!?Dirent {
                const name = self.names.next() orelse return null;
                var buf: [volume.max_path]u8 = undefined;
                const child = if (std.mem.eql(u8, self.path, ".")) name else std.fmt.bufPrint(
                    &buf,
                    "{s}/{s}",
                    .{ self.path, name },
                ) catch return error.Limit;
                const info = try self.files.lstat(.{ .path = child });
                return .{ .name = name, .type = info.type };
            }
        };

        /// The iterator borrows the path and buffer. Each step checks the view's grant.
        pub fn readdirWithFileTypes(self: *const Files, options: List) Admission!Dirents {
            return .{ .files = self.*, .path = options.path, .names = try self.readdir(options) };
        }

        /// Pass the pattern in path. The iterator borrows the caller's buffer.
        pub fn glob(self: *const Files, options: List) Admission!NamesIterator {
            return self.enumerate(options, .glob);
        }

        fn enumerate(
            self: *const Files,
            options: List,
            op: volume.Operation,
        ) Admission!NamesIterator {
            const reply = try self.call(.{
                .op = op,
                .path = options.path,
                .output = .{ .buffer = options.buffer },
            }, null);
            return std.mem.tokenizeScalar(u8, reply.data, 0);
        }

        pub fn mkdir(self: *const Files, options: Directory) Admission!void {
            _ = try self.call(.{
                .op = .mkdir,
                .path = options.path,
                .whole = options.recursive,
            }, null);
        }

        pub fn rename(self: *const Files, options: Rename) Admission!void {
            _ = try self.call(.{ .op = .rename, .path = options.path, .a = options.dest }, null);
        }

        pub fn rm(self: *const Files, options: Remove) Admission!void {
            _ = try self.call(.{
                .op = .remove,
                .path = options.path,
                .whole = options.recursive,
                .start = @intFromBool(options.force),
            }, null);
        }

        pub fn unlink(self: *const Files, options: Path) Admission!void {
            _ = try self.call(.{ .op = .remove, .path = options.path, .start = 2 }, null);
        }

        pub fn rmdir(self: *const Files, options: Directory) Admission!void {
            _ = try self.call(.{
                .op = .remove,
                .path = options.path,
                .whole = options.recursive,
                .start = 4,
            }, null);
        }

        pub fn copyFile(self: *const Files, options: CopyFile) Admission!void {
            _ = try self.call(.{
                .op = .copy,
                .path = options.path,
                .a = options.dest,
                .start = @intFromBool(options.exclusive),
            }, null);
        }

        pub fn cp(self: *const Files, options: Copy) Admission!void {
            _ = try self.call(.{
                .op = .copy,
                .path = options.path,
                .a = options.dest,
                .whole = options.recursive,
                .start = if (options.force) 2 else 3,
            }, null);
        }

        pub fn truncate(self: *const Files, options: Truncate) Admission!void {
            _ = try self.call(.{
                .op = .truncate,
                .path = options.path,
                .start = options.length,
            }, null);
        }

        pub fn writeText(self: *const Files, options: WriteText) Admission!Commit {
            return switch (options.target) {
                .path => |path| self.change(.{
                    .op = .create,
                    .path = path,
                    .a = options.text,
                }, null, null),
                .file => |file| self.change(.{
                    .op = .replace,
                    .path = file.path,
                    .a = options.text,
                }, file, null),
            };
        }

        pub fn edit(self: *const Files, options: Edit) Admission!Commit {
            return self.change(.{
                .op = if (options.replace_all) .all else .edit,
                .path = options.file.path,
                .a = options.old_text,
                .b = options.new_text,
            }, options.file, options.request);
        }
    };

    pub const JavaScript = struct {
        scoped: Scoped,
        session: Sessions,

        /// Run a fresh module without the session's providers or mutable globals.
        /// The caller owns the run. A stop fills `options.diagnostics`.
        pub fn exec(self: *const JavaScript, source: []const u8, options: Exec) ExecError!Run {
            return self.scoped.exec(source, options);
        }

        /// The caller owns the manual cell. The machine and grants must outlive it.
        pub fn spawn(self: *const JavaScript, source: []const u8, options: Options) Error!Cell {
            // `create` takes the previous cell, so each return before it releases the cell here.
            var spare = options.previous;
            errdefer if (spare) |old| old.deinit();
            try self.session.view.owner(null);
            if (options.answers.len != 0 and options.deterministic == null) return error.Limit;
            // A replay must issue the recorded run's operation IDs, so it repeats the run's `id`.
            if (options.answers.len != 0 and options.id == null) return error.Diverged;
            // A sync answer's value reaches the guest as is, so it must be JSON.
            for (options.answers) |answer| if (answer.sync) {
                if (!try std.json.validate(self.session.view.allocator, answer.value)) return error.InvalidJson;
            };
            spare = null;
            var cell = try self.session.view.create(.{
                .all_tools = options.all_tools,
                .bytes = options.bytes,
                .context = options.context,
                .limits = options.limits,
                .stored = options.stored,
                .storage_bytes = options.storage_bytes,
            }, .{
                .source = source,
                .typescript = options.typescript,
                .deterministic = options.deterministic,
                .answers = options.answers,
                .timers = options.timers,
                .previous = options.previous,
                .manual = true,
                .named = true,
                .id = options.id,
            });
            errdefer cell.deinit();
            assert(cell.manual);
            assert(cell.run_id.len != 0);
            if (options.answers.len != 0) try cell.replay();
            return cell;
        }

        /// Restore outstanding calls without dispatching them or retaining the bytes.
        /// Raw snapshots omit host policy and the run name. This view's grants apply to the
        /// restored cell, and its calls carry no operation ID. A checkpoint keeps both.
        /// The first wait reports the values the cell stored before the snapshot as store
        /// events, and the cell keeps waiting when nothing is pending, as under manual timers.
        pub fn restore(self: *const JavaScript, snapshot: []const u8) Error!Cell {
            return self.restoreWith(snapshot, .{});
        }

        /// Restore with a heap size and tighter budgets within the runtime's ceilings.
        pub fn restoreWith(self: *const JavaScript, snapshot: []const u8, limits: Limits) Error!Cell {
            var cell = try self.session.view.thaw(snapshot, false, limits);
            cell.setManual(true);
            cell.unnamed = true;
            return cell;
        }

        /// The first `next` delivers journaled replies in order, or returns the saved wait
        /// without repeating its events. Changes to the workspace or grants refuse it.
        pub fn restoreCheckpoint(self: *const JavaScript, bytes: []const u8, replies: []const Cell.Delivery) Error!Cell {
            return Checkpoint.restore(self.session.view, bytes, replies);
        }
    };

    /// A view cannot edit the grant or retrieve the owner's dispatch function.
    pub const Scoped = struct {
        link: Link,

        /// The caller owns the run. Caller cancellation, revocation and close return
        /// `error.Canceled`. A stop fills `options.diagnostics`.
        pub fn exec(self: Scoped, source: []const u8, options: Exec) ExecError!Run {
            const steps = try self.begin(source, options);
            defer steps.deinit();
            try steps.drive();
            return steps.finish(options.diagnostics);
        }

        /// Start a fresh run the caller drives by step and settle, as `exec` drives it. The
        /// caller owns the steps and finishes them once `step` returns `done`.
        pub fn begin(self: Scoped, source: []const u8, options: Exec) ExecError!*Steps {
            const shared = self.link.branch().shared;
            const steps = try Steps.init(shared);
            errdefer steps.deinit();
            steps.policy = try self.link.snapshot(steps.scratch.allocator(), .{
                .tools = options.tools,
                .limits = options.limits,
            });
            const child = &steps.policy;
            if (!contains(child.grants.languages, "js")) return error.Denied;
            try CellContext.validateInputs(shared.allocator, options.context, options.bytes);
            try shared.io.checkCancel();
            steps.job = .{
                .shared = shared,
                .policy = child,
                .inputs = .{ .context = options.context, .bytes = options.bytes },
                .host = .{ .context = options.event_context, .on_event = options.on_event },
            };
            // Only the owner's views name a run. Only a store journals the run's fetch hops.
            if (options.id) |name| {
                if (child.meter != null or !Cell.validRun(name)) return error.Unsupported;
                if (shared.stored != null) steps.job.meter.run = name;
            }
            if (child.meter != null) {
                // A handler's direct call bypasses the guest wire, but pays for the same bytes.
                var count = Io.Writer.Discarding.init(&.{});
                const limits = options.limits;
                const specified = limits.fuel != null or limits.memory_bytes != null;
                std.json.Stringify.value(.{
                    .source = source,
                    .tools = options.tools,
                    .limits = if (specified) .{
                        .fuel = limits.fuel,
                        .memoryBytes = limits.memory_bytes,
                    } else null,
                }, .{ .emit_null_optional_fields = false }, &count.writer) catch unreachable;
                // The guest wire carries no bytes or callbacks. Charge the context it would carry.
                const context: u64 = if (options.context) |text| ",\"context\":".len + text.len else 0;
                if (!steps.job.charge(count.fullCount() + context, true)) return error.Limit;
                try shared.acquire(child);
                steps.metered = true;
                child.depth += 1;
            }
            // A run that an action starts extends the action's operation ID.
            const origin = self.link.branch().policy.?.operation;
            const nested = if (options.id == null) try origin.next(shared, steps.scratch.allocator()) else null;
            steps.job.name = .{ .id = nested orelse options.id, .nested = nested != null };
            if (try steps.job.open(source, &steps.owned)) |ending| {
                steps.stop(ending);
                return steps;
            }
            steps.cell = &steps.owned;
            try steps.attach();
            return steps;
        }
    };

    const Meter = struct {
        /// The named run whose fetch calls the journal counts across the whole call tree.
        run: ?[]const u8 = null,
        fetches: u32 = 0,
        calls: u32 = 0,
        bytes: u64 = 0,
        remaining: u32 = max_output,
        tree: ?*backend.Cell.Tree = null,
        limits: @FieldType(Capabilities, "limits") = .{},
    };

    // Link a wait only while its driver's wake address remains stable. Close takes the same lock.
    const Job = struct {
        shared: *Shared,
        /// The workspace at restore, advanced only under the file lock.
        recovery_revision: ?u64 = null,
        /// The digest of a stored apply that landed after the restored checkpoint. The run
        /// steps only after `fs.apply` repeats exactly that apply.
        landed: ?stores.Digest = null,
        session: ?*Session = null,
        policy: *const Policy,
        actions: bool = true,
        /// A fresh run's context and byte handles, validated before the run starts.
        inputs: SessionOptions = .{},
        /// A fresh run's event hook. Sessions observe events through their own host.
        host: Host = .{},
        meter: Meter = .{},
        /// A stop the driver decides before the cell ends. Never `ok`.
        stop: ?Outcome.Ending = null,
        node: std.DoublyLinkedList.Node = .{},
        wake: *Io.Event = undefined,
        /// The host the driver delivers to, set when the run starts. Children forward to it.
        delivered: Host = .{},
        /// How a fresh root run names itself before its first step, so its file changes carry
        /// the run's ID from the start. A child run takes its policy's `scope` instead.
        name: ?Name = null,

        const Name = struct {
            /// The caller's `id`, an action's nested ID, or null for a random one.
            id: ?[]const u8 = null,
            nested: bool = false,
        };

        // Only the control thread delivers, so events and forwarded messages never interleave.
        fn notify(self: *Job, event: Event) Io.Cancelable!void {
            if (self.session) |session| session.emit(event);
            const host = self.delivered;
            if (host.on_event) |hook| try hook(host.context, event);
        }

        // Retain under the expiry lock. A callback may return before a delegated run starts.
        fn retainTree(self: *Job) Error!*backend.Cell.Tree {
            self.shared.mutex.lockUncancelable(self.shared.io);
            defer self.shared.mutex.unlock(self.shared.io);
            if (self.policy.closedLocked()) return error.Closed;
            const meter = self.policy.meter.?;
            if (self.policy.parent_tree) |tree| {
                tree.retain();
                return tree;
            }
            if (meter.tree == null) {
                const limits = meter.limits;
                meter.tree = try backend.Cell.Tree.create(limits.memory_bytes, limits.fuel, self.shared.image, &self.shared.locales);
            }
            const tree = meter.tree.?;
            tree.retain();
            return tree;
        }

        // Open and start a fresh cell in `cell`, or return the stop that prevented it.
        fn open(
            self: *Job,
            source: []const u8,
            cell: *Cell,
        ) (Admission || Io.Cancelable)!?Outcome.Ending {
            const shared = self.shared;
            const limits = self.policy.grants.limits;
            // A heap too small for the image stops the run at its heap limit, as a child does.
            const heap_limit: Outcome.Ending = .{ .limited = .memory_bytes };
            const raw = if (self.policy.meter != null) raw: {
                const tree = try self.retainTree();
                defer tree.release();
                const opened = backend.Cell.openChild(tree, limits.memory_bytes, limits.fuel);
                break :raw opened catch |err| switch (err) {
                    error.NoFuel => return .{ .limited = .fuel },
                    error.OutOfMemory => return heap_limit,
                    else => |other| return other,
                };
            } else isolated: {
                const opened = backend.Cell.openIsolated(
                    limits.memory_bytes,
                    limits.fuel,
                    shared.image,
                    &shared.locales,
                );
                break :isolated opened catch |err| switch (err) {
                    error.OutOfMemory => return heap_limit,
                    else => |other| return other,
                };
            };
            cell.* = try Cell.init(.{
                .allocator = shared.allocator,
                .shared = shared,
                .policy = self.policy,
            }, raw);
            if (self.name) |name| {
                const named = if (name.nested) cell.nameNested(name.id.?) else cell.nameRun(name.id);
                named catch |err| {
                    cell.deinit();
                    return err;
                };
            }
            self.start(cell, source) catch |err| {
                cell.deinit();
                return switch (err) {
                    error.Closed => .cancelled,
                    error.ReportLimit => .{ .limited = .output_bytes },
                    else => |other| other,
                };
            };
            assert(cell.steps != 0);
            return null;
        }

        fn start(self: *Job, cell: *Cell, source: []const u8) Error!void {
            const language: Language = if (self.shared.typescript) .ts else .js;
            const gpa = self.shared.allocator;
            const names = try self.policy.toolNames(gpa);
            defer gpa.free(names);
            var init: Io.Writer.Allocating = .init(gpa);
            defer init.deinit();
            CellContext.writeInit(&init.writer, .{
                .storage = 0,
                .options = self.inputs,
                .names = names,
                .policy = self.policy,
            }) catch return error.OutOfMemory;
            try cell.update(cell.raw.?.startWithLanguage(init.written(), source, language));
        }

        fn attach(self: *Job, wake: *Io.Event) void {
            const shared = self.shared;
            shared.mutex.lockUncancelable(shared.io);
            defer shared.mutex.unlock(shared.io);
            self.wake = wake;
            shared.active.append(&self.node);
            assert(shared.active.last == &self.node);
            assert(self.node.next == null);
        }

        fn detach(self: *Job) void {
            const shared = self.shared;
            shared.mutex.lockUncancelable(shared.io);
            defer shared.mutex.unlock(shared.io);
            shared.active.remove(&self.node);
            assert(shared.active.last != &self.node);
            assert(shared.active.first != &self.node);
        }

        const Route = union(enum) {
            files: guest.Action,
            load,
            exec,
            script: script.Language,
            net,
            search,
            custom: Action,
        };

        fn output(self: *Job, amount: u64) bool {
            self.shared.mutex.lockUncancelable(self.shared.io);
            defer self.shared.mutex.unlock(self.shared.io);
            if (self.policy.closedLocked()) return false;
            const meter = self.policy.meter orelse &self.meter;
            if (amount > meter.remaining) return false;
            meter.remaining -= @intCast(amount);
            return true;
        }

        fn charge(self: *Job, bytes: u64, request: bool) bool {
            // A retained view must observe expiry before touching its caller's stack meter.
            self.shared.mutex.lockUncancelable(self.shared.io);
            defer self.shared.mutex.unlock(self.shared.io);
            if (self.policy.closedLocked()) return false;
            const meter = self.policy.meter orelse &self.meter;
            if (request and (self.policy.depth >= 16 or meter.calls == max_pending)) return false;
            if (bytes > (64 << 20) - meter.bytes) return false;
            meter.calls += @intFromBool(request);
            meter.bytes += bytes;
            assert(meter.calls <= max_pending);
            assert(meter.bytes <= 64 << 20);
            return true;
        }

        fn action(self: *Job, call: Call) ?Route {
            if (!self.actions) return null;
            // A flat name, so a harness's own `search` reaches the host without the tool.
            if (self.shared.search and std.mem.eql(u8, call.tool, "search") and
                contains(self.policy.grants.tools, "search")) return .search;
            const dot = std.mem.indexOfScalar(u8, call.tool, '.') orelse return null;
            const name = call.tool[0..dot];
            if (contains(self.policy.grants.languages, "js") and std.mem.eql(u8, call.tool, "js.exec"))
                return .exec;
            if (contains(self.policy.grants.languages, "py") and std.mem.eql(u8, call.tool, "py.exec"))
                return .{ .script = .py };
            if (contains(self.policy.grants.languages, "sh") and std.mem.eql(u8, call.tool, "sh.exec"))
                return .{ .script = .sh };
            if (self.policy.files and std.mem.eql(u8, name, "fs")) {
                const action_name = call.tool[dot + 1 ..];
                if (std.mem.eql(u8, action_name, "load")) return .load;
                const op = std.meta.stringToEnum(guest.Action, action_name) orelse return null;
                return .{ .files = op };
            }
            if (!contains(self.policy.grants.tools, name)) return null;
            if (self.shared.network != null and std.mem.eql(u8, call.tool, "net.fetch"))
                return .net;
            for (self.shared.custom) |spec| {
                if (!std.mem.eql(u8, name, spec.name)) continue;
                for (spec.actions) |item| {
                    if (std.mem.eql(u8, call.tool[dot + 1 ..], item.name))
                        return .{ .custom = item };
                }
            }
            return null;
        }

        fn invocation(self: *Job, child: *Policy) Admission!void {
            const shared = self.shared;
            shared.mutex.lockUncancelable(shared.io);
            defer shared.mutex.unlock(shared.io);
            if (self.policy.closedLocked()) return error.Closed;
            assert(self.policy.depth < 16);
            child.* = self.policy.*;
            child.meter = self.policy.meter orelse &self.meter;
            child.parent_tree = self.meter.tree orelse self.policy.parent_tree;
            child.depth += 1;
            for (&shared.slots) |*slot| {
                if (slot.* == null) {
                    const b = try shared.arena.allocator().create(Branch);
                    b.* = .{ .shared = shared };
                    slot.* = b;
                }
                const b = slot.*.?;
                if (b.policy != null or b.generation == std.math.maxInt(u64)) continue;
                b.generation += 1;
                return b.bind(child);
            }
            return error.Limit;
        }

        fn expire(self: *Job, link: Link) void {
            const shared = self.shared;
            shared.mutex.lockUncancelable(shared.io);
            defer shared.mutex.unlock(shared.io);
            const b = link.branch();
            assert(b.generation == link.generation);
            assert(b.policy != null);
            b.policy = null;
            shared.wakeClosed();
        }

        fn custom(self: *Job, handler: Action, call: Call) (Admission || Io.Cancelable)!Answer {
            try self.shared.acquire(self.policy);
            defer self.shared.release();
            var child: Policy = undefined;
            try self.invocation(&child);
            defer self.expire(child.branch.?);
            var view = child.borrow();
            view.fs.metered = true;
            const answer = try handler.run(handler.context, self.shared.io, .{
                .runtime = view,
                .id = call.id,
                .name = call.tool,
                .input = call.input,
                .omitted = call.omitted,
                .allocator = self.shared.allocator,
            });
            const size = switch (answer) {
                inline else => |data| data.len,
            };
            if (!self.charge(size, false)) {
                if (self.policy.closed()) return error.Closed;
                return .{ .message = "Limit" };
            }
            return answer;
        }

        // A guest reads a file system error by its Node code, such as `EXDEV`.
        fn fileRefusal(err: anytype) Answer {
            const code: []const u8 = switch (err) {
                error.NotFound => "ENOENT",
                error.Exists => "EEXIST",
                error.NotDirectory => "ENOTDIR",
                error.IsDirectory => "EISDIR",
                error.NotEmpty => "ENOTEMPTY",
                error.Loop => "ELOOP",
                error.CrossDevice => "EXDEV",
                error.Busy => "EBUSY",
                else => return refusal(err),
            };
            return .{ .message = code };
        }

        // A guest reads a denial and a bound by name, as a file read past the budget rejects
        // with `Limit`. Other host errors can carry private detail.
        fn refusal(err: anytype) Answer {
            const name = @errorName(err);
            assert(!std.mem.eql(u8, name, "Canceled"));
            const public = std.mem.eql(u8, name, "Denied") or std.mem.eql(u8, name, "Limit");
            return .{ .message = if (public) name else "Tool failed" };
        }

        const Receipts = struct { owner: *stores.Owner, run: []const u8, sequence: u32 };

        // A named run on a stored runtime numbers its fetch calls across the call tree.
        fn receipts(self: *Job) ?Receipts {
            const shared = self.shared;
            shared.mutex.lockUncancelable(shared.io);
            defer shared.mutex.unlock(shared.io);
            const meter = self.policy.meter orelse &self.meter;
            const name = meter.run orelse return null;
            const owner = shared.stored orelse return null;
            defer meter.fetches += 1;
            assert(journal.valid(name));
            return .{ .owner = owner, .run = name, .sequence = meter.fetches };
        }

        const Request = struct {
            source: []const u8,
            child: Policy,
            context: ?[]const u8,
            bytes: []const Bytes,
        };

        fn requestFor(self: *Job, scratch: Allocator, input: []const u8) !Request {
            const request = try std.json.parseFromSliceLeaky(std.json.Value, scratch, input, .{});
            if (request != .object) return error.InvalidJson;
            const source = Adapter.field(request, "source") catch return error.InvalidJson;
            const tools = request.object.get("tools");
            const limits = request.object.get("limits");
            const attached = request.object.get("context");
            const handles = request.object.get("bytes");
            const count: u32 = 1 + @as(u32, @intFromBool(tools != null)) +
                @intFromBool(attached != null) + @intFromBool(handles != null);
            if (request.object.count() != count + @intFromBool(limits != null))
                return error.InvalidJson;
            const context: ?[]const u8 = if (attached) |value|
                try std.json.Stringify.valueAlloc(scratch, value, .{})
            else
                null;
            if (context) |text| if (text.len > max_context) return error.Limit;
            const bytes = try guestBytes(scratch, handles);
            var options: Scope = .{};
            if (tools) |list| {
                if (list != .array) return error.InvalidJson;
                if (list.array.items.len > self.policy.grants.tools.len + 2) return error.Denied;
                const names = try scratch.alloc([]const u8, list.array.items.len);
                for (list.array.items, names) |name, *dest| {
                    if (name != .string) return error.InvalidJson;
                    dest.* = name.string;
                }
                options.tools = names;
            }
            if (limits) |object| {
                if (object != .object) return error.InvalidJson;
                var it = object.object.iterator();
                while (it.next()) |entry| {
                    const value = entry.value_ptr.*;
                    if (value != .integer or value.integer <= 0) return error.InvalidJson;
                    if (std.mem.eql(u8, entry.key_ptr.*, "fuel")) {
                        options.limits.fuel = @intCast(value.integer);
                    } else if (std.mem.eql(u8, entry.key_ptr.*, "memoryBytes")) {
                        options.limits.memory_bytes = std.math.cast(u32, value.integer) orelse
                            return error.Limit;
                    } else return error.InvalidJson;
                }
            }
            const child = child: {
                self.shared.mutex.lockUncancelable(self.shared.io);
                defer self.shared.mutex.unlock(self.shared.io);
                break :child try self.policy.narrow(scratch, options);
            };
            if (!contains(child.grants.languages, "js")) return error.Denied;
            return .{ .source = source, .child = child, .context = context, .bytes = bytes };
        }

        /// The guest prelude sends each handle as base64. The child copies the decoded bytes.
        fn guestBytes(scratch: Allocator, handles: ?std.json.Value) ![]const Bytes {
            const object = handles orelse return &.{};
            if (object != .object) return error.InvalidJson;
            if (object.object.count() > max_handles) return error.Limit;
            const result = try scratch.alloc(Bytes, object.object.count());
            var it = object.object.iterator();
            var total: u64 = 0;
            for (result) |*dest| {
                const entry = it.next().?;
                const text = entry.value_ptr.*;
                if (text != .string) return error.InvalidJson;
                const decoder = std.base64.standard.Decoder;
                const size = decoder.calcSizeForSlice(text.string) catch return error.InvalidJson;
                total += entry.key_ptr.len + size;
                if (total > max_bytes) return error.Limit;
                const data = try scratch.alloc(u8, size);
                decoder.decode(data, text.string) catch return error.InvalidJson;
                dest.* = .{ .name = entry.key_ptr.*, .data = data };
            }
            assert(it.next() == null);
            assert(total <= max_bytes);
            return result;
        }

        // Private file calls run on the control thread, one at a time.
        fn files(self: *Job, op: guest.Action, input: []const u8, operation: []const u8) ![]const u8 {
            const gpa = self.shared.allocator;
            var arena = Arena.init(gpa);
            defer arena.deinit();
            const dispatcher: guest = .{
                .files = .{ .view = self.policy.branch.?, .operation = operation },
                .scratch = arena.allocator(),
                .size = @min(volume.max_file, self.policy.grants.limits.memory_bytes),
            };
            var encoded = Io.Writer.Allocating.init(gpa);
            defer encoded.deinit();
            try dispatcher.dispatch(op, input, &encoded.writer);
            return encoded.toOwnedSlice();
        }

        /// `py.exec` from a guest: `{source, stdin?, argv?}` in, and `{exitCode, stdout, stderr}`
        /// out, as `Runtime.Python.run` runs it with the job's view. When a lazy file can make
        /// the script wait, `Machine.dispatch` enters it in the calling cell instead.
        fn python(self: *Job, input: []const u8, caller: Caller) ![]const u8 {
            const gpa = self.shared.allocator;
            var arena = Arena.init(gpa);
            defer arena.deinit();
            const PyRequest = struct {
                source: []const u8,
                stdin: []const u8 = "",
                argv: []const []const u8 = &.{},
            };
            const request = std.json.parseFromSliceLeaky(PyRequest, arena.allocator(), input, .{
                .ignore_unknown_fields = true,
            }) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.Unsupported,
            };
            const python_view: Runtime.Python = .{ .link = self.policy.branch.? };
            var stepping = try python_view.beginWith(request.source, .{
                .stdin = request.stdin,
                .argv = request.argv,
            }, caller);
            defer stepping.deinit();
            var result = try stepping.finish();
            defer result.deinit();
            return reply(gpa, result);
        }

        /// `sh.exec` from a guest: the source as a JSON string in, and the reply `python`
        /// returns, as `Runtime.Shell.run` runs it with the job's view. A lazy mount enters it
        /// in the calling cell, as `python` describes.
        fn sh(self: *Job, input: []const u8, caller: Caller) ![]const u8 {
            // A core without the shell never grants `sh`, so it links no script runner.
            if (comptime @hasDecl(shell, "unavailable")) return error.Unsupported;
            const gpa = self.shared.allocator;
            var arena = Arena.init(gpa);
            defer arena.deinit();
            // The same parse as a nested shell script's source in `Script.run`.
            const parse = std.json.parseFromSliceLeaky;
            const source = parse([]const u8, arena.allocator(), input, .{}) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.Unsupported,
            };
            const shell_view: Runtime.Shell = .{ .link = self.policy.branch.? };
            var stepping = try shell_view.beginWith(source, caller);
            defer stepping.deinit();
            var result = try stepping.finish();
            defer result.deinit();
            return reply(gpa, result);
        }

        // A finished script in the order `Script.run` writes its result.
        fn reply(gpa: Allocator, result: sdk_python.Execution) ![]const u8 {
            var encoded = Io.Writer.Allocating.init(gpa);
            defer encoded.deinit();
            try std.json.Stringify.value(.{
                .exitCode = result.exit_code,
                .stderr = result.stderr,
                .stdout = result.stdout,
            }, .{}, &encoded.writer);
            assert(encoded.written().len != 0);
            return encoded.toOwnedSlice();
        }

        fn admit(self: *Job, call: Call) bool {
            const route = self.action(call);
            // Every run fires timers. A session rejects an unknown tool's promise, and a fresh
            // run stops at the call.
            if (self.session == null and call.timer_ms == null and route == null) {
                self.stop = .{ .denied = call.tool };
                return false;
            }
            if (route != null and route.? == .exec) {
                var arena = Arena.init(self.shared.allocator);
                defer arena.deinit();
                _ = self.requestFor(arena.allocator(), call.input) catch |err| {
                    self.stop = switch (err) {
                        error.Denied => .{ .denied = "js.exec" },
                        error.Closed => .cancelled,
                        else => .{ .failed = .{ .message = "Invalid js.exec request." } },
                    };
                    return false;
                };
            }
            if (call.timer_ms == null and !self.charge(call.input.len, true)) {
                self.stop = .{ .limited = .operations };
                return false;
            }
            assert(self.stop == null);
            return true;
        }
    };

    /// Host work the step core leaves to its owner. A token is unique within the runtime.
    pub const Work = struct {
        token: u64,
        kind: Kind,

        pub const Kind = union(enum) {
            /// The action runs with the invocation, whose view expires when the token settles.
            tool: struct { action: Action, invocation: Invocation },
            /// The transport sends one checked hop to this URL.
            fetch: []const u8,
            /// The timer fires after this many milliseconds.
            timer: u32,
            /// The host awaits every answer its fs backends owe, then settles the token as a
            /// timer that fired. The file call that waited then runs again.
            load,
        };
    };

    // The step core under every run (006-host-abi): a tree of jobs whose host calls surface at
    // the root as work. It never blocks or waits. Its owner runs each work item and settles it.
    const Machine = struct {
        shared: *Shared,
        nodes: std.ArrayList(*Node) = .empty,
        flights: std.ArrayList(Flight) = .empty,
        /// Work reported since the owner last took it. H1: each host call enters it once.
        work: std.ArrayList(Work) = .empty,
        /// A `next` loop gathers the root's events and owns its host calls and manual timers.
        loop: ?*Cell.Loop = null,

        /// The answer to one work item. The machine frees a response's location and body.
        const max_rounds = 64;

        const Node = struct {
            job: *Job,
            cell: *Cell,
            outcome: Outcome,
            parent: ?*Node = null,
            /// The parent's `js.exec` call this child answers.
            call: u32 = 0,
            seen: u64 = 0,
            done: bool = false,
            /// A child that failed inside the core. Its parent's call reads `Tool failed`.
            broken: bool = false,
            /// Admitted calls not yet dispatched, in report order.
            queued: std.ArrayList(u32) = .empty,
            links: std.ArrayList(Checkpoint.Link) = .empty,
            child: ?*Child = null,
        };

        // A nested run owns its job, policy, cell and request copies.
        const Child = struct {
            arena: Arena,
            policy: Policy,
            job: Job,
            cell: Cell,

            fn restore(child: *Child, saved: *const Checkpoint) Error!void {
                const limits = child.policy.grants.limits;
                const fuel = saved.loan orelse return error.InvalidSnapshot;
                if (fuel > limits.fuel or saved.memory > limits.memory_bytes) return error.InvalidSnapshot;
                child.cell = try saved.open(.{
                    .allocator = child.job.shared.allocator,
                    .shared = child.job.shared,
                    .policy = &child.policy,
                });
                errdefer child.cell.deinit();
                const raw = &child.cell.raw.?;
                try raw.rejoin(child.policy.parent_tree.?, limits.memory_bytes, fuel);
                child.job.meter.tree = raw.tree;
            }
        };

        const Flight = struct {
            token: u64,
            /// Null once its job ended. The owner can still hold the token, so the flight
            /// keeps its bytes until it settles or the machine ends.
            node: ?*Node,
            id: u32,
            kind: Kind,

            const Kind = union(enum) { timer, child: *Node, tool: *Grant, fetch: *Fetch, load: *Load };
        };

        // A guest file call that waits on a backend's answer, with its own input copy. A null
        // operation is the Node library's `fs.load`, which only waits.
        const Load = struct { op: ?guest.Action, tool: []u8, input: []u8 };

        // A custom call's view and its own copies of the call's strings.
        const Grant = struct {
            policy: Policy = undefined,
            tool: []const u8 = "",
            input: []const u8 = "",
            operation: []const u8 = "",
            nested: u32 = 0,
            live: bool = false,
        };

        // A fetch call across its hops. It holds one admission until it answers.
        const Fetch = struct { arena: Arena, url: []const u8 = "", hop: u8 = 0, record: ?Job.Receipts = null };

        fn init(shared: *Shared, job: *Job, cell: *Cell) Error!Machine {
            const gpa = shared.allocator;
            var m: Machine = .{ .shared = shared };
            const node = try gpa.create(Node);
            errdefer gpa.destroy(node);
            node.* = .{ .job = job, .cell = cell, .outcome = .{ .arena = .init(gpa) } };
            cell.job = job;
            if (cell.run_id.len == 0 and !cell.unnamed) try cell.nameRun(null);
            try m.nodes.append(gpa, node);
            assert(m.root() == node);
            assert(m.flights.items.len == 0);
            return m;
        }

        fn deinit(m: *Machine) void {
            const gpa = m.shared.allocator;
            for (m.flights.items) |flight| m.free(flight);
            m.flights.deinit(gpa);
            m.work.deinit(gpa);
            var i = m.nodes.items.len;
            while (i > 0) {
                i -= 1;
                m.destroy(m.nodes.items[i]);
            }
            m.nodes.deinit(gpa);
            m.* = undefined;
        }

        fn root(m: *const Machine) *Node {
            assert(m.nodes.items.len != 0);
            return m.nodes.items[0];
        }

        /// Write the stable operation ID of call `local` in `node`: the run's ID, the call
        /// number of each enclosing `js.exec` from the root, then `local`. The caller passes the
        /// root's cell, since the root node's pointer goes stale when the owner moves the cell.
        fn writeOperation(root_cell: *const Cell, w: *Io.Writer, node: *const Node, local: u32) Io.Writer.Error!void {
            // An unnamed run's calls carry an empty operation ID.
            if (root_cell.run_id.len == 0) {
                assert(root_cell.unnamed);
                return;
            }
            // Depth stays below 16, so a chain never exceeds the root, 16 children and the call.
            var chain: [18]u32 = undefined;
            chain[0] = local;
            var depth: u32 = 1;
            var at = node;
            while (at.parent) |parent| : (at = parent) {
                assert(depth < chain.len);
                chain[depth] = at.call;
                depth += 1;
            }
            if (root_cell.loop) |loop| assert(at == loop.machine.root());
            try w.writeAll(root_cell.run_id);
            while (depth > 0) {
                depth -= 1;
                try w.print("/{d}", .{chain[depth]});
            }
        }

        /// The operation ID of call `local` in `node`, owned by `gpa`.
        fn operation(m: *const Machine, gpa: Allocator, node: *const Node, local: u32) Error![]u8 {
            var out = Io.Writer.Allocating.init(gpa);
            errdefer out.deinit();
            writeOperation(m.root().cell, &out.writer, node, local) catch return error.OutOfMemory;
            return out.toOwnedSlice() catch error.OutOfMemory;
        }

        /// The root's outcome, which the caller then owns.
        fn take(m: *Machine) Outcome {
            const node = m.root();
            assert(node.done);
            const outcome = node.outcome;
            node.outcome = .{ .arena = .init(m.shared.allocator) };
            return outcome;
        }

        /// True while the token's call still waits for the owner's reply.
        fn live(m: *const Machine, token: u64) bool {
            for (m.flights.items) |flight| {
                if (flight.token == token) return flight.node != null;
            }
            return false;
        }

        fn waiting(m: *const Machine) bool {
            for (m.flights.items) |flight| {
                if (flight.node != null and flight.kind != .child) return true;
            }
            return false;
        }

        /// H4: return once the root ended, after `max_rounds`, or when every call that can
        /// still move needs the owner.
        fn step(m: *Machine) (Error || Io.Cancelable)!Progress {
            for (0..max_rounds) |_| {
                var progress = false;
                // Children come after their parents, so a child moves before its parent reads
                // its answer.
                var i = m.nodes.items.len;
                while (i > 0) {
                    i -= 1;
                    if (try m.advance(m.nodes.items[i])) progress = true;
                }
                try m.sweep();
                if (m.root().done) return .done;
                if (!progress) return if (m.waiting()) .waiting else .idle;
            }
            assert(!m.root().done);
            return .slice;
        }

        /// H3: settle a token once. An unknown or dead token changes no job.
        fn settle(m: *Machine, token: u64, reply: WorkReply) (Error || Io.Cancelable)!void {
            const index = for (m.flights.items, 0..) |flight, i| {
                if (flight.token == token) break i;
            } else return m.discard(reply);
            const flight = m.flights.orderedRemove(index);
            assert(flight.kind != .child);
            const node = flight.node orelse {
                m.discard(reply);
                return m.free(flight);
            };
            switch (flight.kind) {
                .child => unreachable,
                .timer => try m.answer(node, flight.id, .{ .value = "null" }),
                .load => |load| {
                    defer m.free(flight);
                    m.discard(reply);
                    const op = load.op orelse
                        return m.answer(node, flight.id, .{ .value = "null" });
                    const call: Call = .{ .id = flight.id, .tool = load.tool, .input = load.input };
                    _ = try m.files(node, call, op);
                },
                .tool => |grant| {
                    defer m.free(flight);
                    m.retire(grant);
                    const job = node.job;
                    // A host may answer a tool with a fetch's failure, which reads as its own.
                    const reply_answer: Answer = switch (reply) {
                        .answer => |answered| answered,
                        .fetched => |network_reply| failed: {
                            m.discard(reply);
                            break :failed .{ .message = switch (network_reply) {
                                .message => |text| text,
                                .response => "Tool failed",
                            } };
                        },
                        .fired => .{ .message = "Tool failed" },
                    };
                    const size = switch (reply_answer) {
                        inline else => |data| data.len,
                    };
                    if (job.charge(size, false)) return m.answer(node, flight.id, reply_answer);
                    // A revoked view's call reads as a failed tool, as other host errors do.
                    const text = if (job.policy.closed()) "Tool failed" else "Limit";
                    try m.answer(node, flight.id, .{ .message = text });
                },
                // A host may answer a fetch with a tool's failure, as `{"failed":true}` does.
                .fetch => |state| try m.landed(node, flight.id, state, switch (reply) {
                    .fetched => |network_reply| network_reply,
                    .answer => |answered| .{ .message = switch (answered) {
                        .message => |text| text,
                        .value => "Tool failed",
                    } },
                    .fired => .{ .message = "Tool failed" },
                }),
            }
        }

        fn discard(m: *Machine, reply: WorkReply) void {
            if (reply != .fetched or reply.fetched != .response) return;
            const gpa = m.shared.allocator;
            gpa.free(reply.fetched.response.body);
            gpa.free(reply.fetched.response.location);
        }

        fn destroy(m: *Machine, node: *Node) void {
            const gpa = m.shared.allocator;
            node.cell.job = null;
            node.queued.deinit(gpa);
            node.links.deinit(gpa);
            node.outcome.deinit();
            if (node.child) |child| {
                child.cell.deinit();
                child.arena.deinit();
                gpa.destroy(child);
            }
            gpa.destroy(node);
        }

        fn free(m: *Machine, flight: Flight) void {
            const gpa = m.shared.allocator;
            switch (flight.kind) {
                .timer, .child => {},
                .load => |load| {
                    gpa.free(load.tool);
                    gpa.free(load.input);
                    gpa.destroy(load);
                },
                .tool => |grant| {
                    m.retire(grant);
                    gpa.free(grant.tool);
                    gpa.free(grant.input);
                    gpa.free(grant.operation);
                    gpa.destroy(grant);
                },
                .fetch => |state| m.drop(state),
            }
        }

        fn drop(m: *Machine, state: *Fetch) void {
            m.shared.release();
            state.arena.deinit();
            m.shared.allocator.destroy(state);
        }

        // Expire the invocation's view and return its admission.
        fn retire(m: *Machine, grant: *Grant) void {
            if (!grant.live) return;
            grant.live = false;
            const shared = m.shared;
            {
                shared.mutex.lockUncancelable(shared.io);
                defer shared.mutex.unlock(shared.io);
                const link = grant.policy.branch.?;
                const b = link.branch();
                assert(b.generation == link.generation);
                assert(b.policy != null);
                b.policy = null;
                shared.wakeClosed();
            }
            shared.release();
        }

        fn nextToken(m: *Machine) u64 {
            const shared = m.shared;
            shared.mutex.lockUncancelable(shared.io);
            defer shared.mutex.unlock(shared.io);
            shared.tokens += 1;
            assert(shared.tokens != 0);
            return shared.tokens;
        }

        // H1: a call enters the owner's work with its flight in one step.
        fn issue(m: *Machine, node: *Node, id: u32, kind: Flight.Kind, work: Work.Kind) Error!void {
            const gpa = m.shared.allocator;
            try m.flights.ensureUnusedCapacity(gpa, 1);
            try m.work.ensureUnusedCapacity(gpa, 1);
            const token_id = m.nextToken();
            m.flights.appendAssumeCapacity(.{ .token = token_id, .node = node, .id = id, .kind = kind });
            m.work.appendAssumeCapacity(.{ .token = token_id, .kind = work });
            assert(m.flights.items.len >= m.work.items.len or m.work.items.len != 0);
        }

        // A child's failure answers its parent's call. A root's failure fails the run.
        fn advance(m: *Machine, node: *Node) (Error || Io.Cancelable)!bool {
            if (node.done) return false;
            if (node.parent == null) return m.move(node);
            return m.move(node) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => |other| {
                    try m.fail(node, other);
                    return true;
                },
            };
        }

        fn fail(m: *Machine, node: *Node, err: Error) Error!void {
            assert(node.parent != null);
            if (node.done) return;
            node.job.stop = switch (err) {
                error.Storage, error.OwnershipLost, error.Uncertain, error.Corrupt, error.StaleSnapshot => return err,
                error.Closed => .cancelled,
                error.ReportLimit => .{ .limited = .output_bytes },
                else => null,
            };
            node.broken = node.job.stop == null;
            try m.end(node);
        }

        fn move(m: *Machine, node: *Node) (Error || Io.Cancelable)!bool {
            const job = node.job;
            const cell = node.cell;
            if (job.policy.closed()) {
                job.stop = .cancelled;
                try m.end(node);
                return true;
            }
            if (cell.steps == node.seen) return false;
            node.seen = cell.steps;
            if (!try m.deliver(node)) {
                try m.end(node);
                return true;
            }
            switch (cell.current.status) {
                .paused => {
                    try cell.proceed();
                    return true;
                },
                .ok, .failed, .limited => {
                    try m.end(node);
                    return true;
                },
                .waiting => {},
            }
            if (cell.callCount() > max_pending) {
                job.stop = .{ .limited = .operations };
                try m.end(node);
                return true;
            }
            // The next loop never lends the cell's budget, since a lending cell cannot snapshot.
            const lends = m.loop == null or node.parent != null;
            if (lends and job.meter.tree == null) job.meter.tree = try cell.raw.?.share();
            try m.queue(node);
            try m.dispatch(node);
            return true;
        }

        // Keep the prefix before a refusal. A child's messages reach the root's host.
        fn deliver(m: *Machine, node: *Node) (Error || Io.Cancelable)!bool {
            const job = node.job;
            const events = node.cell.current.events;
            if (m.loop) |loop| {
                if (node.parent == null) return loop.gather(&node.outcome, job, events);
                if (node.cell.manual) return loop.collect(node);
            }
            const gpa = m.shared.allocator;
            for (events) |event| {
                if (event == .call) {
                    if (!job.admit(event.call)) return false;
                    try node.queued.append(gpa, event.call.id);
                }
                if (node.parent == null) {
                    try job.notify(event);
                } else if (event == .message) try m.root().job.notify(event);
                if (!try node.outcome.take(event, job)) {
                    job.stop = .{ .limited = .output_bytes };
                    return false;
                }
            }
            return true;
        }

        // A restored wait has no call events. Manual nodes dispatch from the live list.
        fn queue(m: *Machine, node: *Node) Error!void {
            const gpa = m.shared.allocator;
            for (m.flights.items) |*flight| {
                if (flight.node != node or flight.kind != .timer) continue;
                if (node.cell.find(flight.id) == null) flight.node = null;
            }
            if (m.loop == null or (node.parent != null and !node.cell.manual)) return;
            for (node.cell.pendingCalls()) |call| {
                if (m.flying(node, call.id)) continue;
                if (std.mem.indexOfScalar(u32, node.queued.items, call.id) != null) continue;
                try node.queued.append(gpa, call.id);
            }
        }

        fn flying(m: *const Machine, node: *const Node, id: u32) bool {
            for (m.flights.items) |flight| {
                if (flight.node == node and flight.id == id) return true;
            }
            return false;
        }

        // Start each queued call once. A call the core answers at once ends the pass, since its
        // answer replaces the cell's report.
        fn dispatch(m: *Machine, node: *Node) (Error || Io.Cancelable)!void {
            const job = node.job;
            const cell = node.cell;
            const owner = m.loop != null and (node.parent == null or cell.manual);
            // A waiting script holds up to half the cell's fuel, so the cell's next one starts
            // when it ends and borrows from what is left, as if neither had waited.
            var held: [max_pending]u32 = undefined;
            var held_len: u32 = 0;
            defer for (held[0..held_len]) |id| node.queued.appendAssumeCapacity(id);
            while (node.queued.items.len != 0) {
                const id = node.queued.orderedRemove(0);
                const index = cell.find(id) orelse continue;
                const call = cell.calls.items[index];
                if (call.timer_ms) |delay| {
                    if (owner and m.loop.?.timers == .manual) continue;
                    try m.issue(node, id, .timer, .{ .timer = delay });
                    continue;
                }
                if (owner and cell.manual and cell.raw != null and id < first_leaf) {
                    if (Script.languageOf(call)) |lang| {
                        if (contains(job.policy.grants.languages, @tagName(lang))) {
                            if (!job.charge(call.input.len, true)) {
                                job.stop = .{ .limited = .operations };
                                return m.end(node);
                            }
                            return cell.enter(index, lang);
                        }
                    }
                }
                const route = job.action(call) orelse {
                    // A child cannot route a withheld grant to the Brain as a new tool.
                    if (owner and node.parent != null and (m.root().job.action(call) != null or
                        (Script.languageOf(call) != null and call.id < first_leaf)))
                    {
                        job.stop = .{ .denied = call.tool };
                        return m.end(node);
                    }
                    if (owner or !cell.raw.?.session) continue;
                    const gpa = m.shared.allocator;
                    const message = try gpa.print("Unknown tool: {s}", .{call.tool});
                    defer gpa.free(message);
                    return m.answer(node, id, .{ .message = message });
                };
                if (has_scripts and route == .script and cell.hasLive()) {
                    held[held_len] = id;
                    held_len += 1;
                    continue;
                }
                if (owner and !job.admit(call)) return m.end(node);
                const settled = switch (route) {
                    .files => |op| try m.files(node, call, op),
                    .load => blk: {
                        try m.wait(node, call, null);
                        break :blk true;
                    },
                    .exec => try m.spawn(node, call, null),
                    .script => |lang| blk: {
                        // The script enters the cell, so its calls and loads wait as the cell's.
                        if (has_scripts and m.waits(job)) return cell.enter(index, lang);
                        break :blk try m.interpret(node, call, lang);
                    },
                    .net => try m.fetch(node, call),
                    .search => try m.search(node, call),
                    .custom => |handler| try m.tool(node, call, handler),
                };
                if (settled) return;
            }
        }

        fn answer(m: *Machine, node: *Node, id: u32, reply: Answer) Error!void {
            const result = switch (reply) {
                .value => |value| node.cell.resolve(.{ .id = id, .value = value }),
                .message => |message| node.cell.reject(.{ .id = id, .message = message }),
            };
            result catch |err| {
                if (node.parent == null or node.cell.manual) return err;
                try m.fail(node, err);
            };
        }

        fn files(m: *Machine, node: *Node, call: Call, op: guest.Action) (Error || Io.Cancelable)!bool {
            const job = node.job;
            const gpa = m.shared.allocator;
            var owned: ?[]const u8 = null;
            defer if (owned) |bytes| gpa.free(bytes);
            const result: Answer = result: {
                m.shared.acquire(job.policy) catch |err| break :result Job.refusal(err);
                defer m.shared.release();
                // Each change carries the call's operation ID, which a retry and a restore repeat.
                const id = try m.operation(gpa, node, call.id);
                defer gpa.free(id);
                const bytes = job.files(op, call.input, id) catch |err| switch (err) {
                    error.Storage, error.OwnershipLost, error.Uncertain, error.Corrupt => |failure| return failure,
                    error.Pending => {
                        try m.wait(node, call, op);
                        return true;
                    },
                    else => break :result Job.fileRefusal(err),
                };
                owned = bytes;
                if (!job.charge(bytes.len, false)) break :result .{ .message = "Limit" };
                break :result .{ .value = bytes };
            };
            try m.answer(node, call.id, result);
            return true;
        }

        /// Answers `search` from the custom actions the view grants (`sdk_search`).
        fn search(m: *Machine, node: *Node, call: Call) Error!bool {
            const job = node.job;
            assert(m.shared.search);
            assert(std.mem.eql(u8, call.tool, "search"));
            var arena = Arena.init(m.shared.allocator);
            defer arena.deinit();
            const scratch = arena.allocator();
            const result: Answer = result: {
                const request = sdk_search.parseRequest(scratch, call.input) catch |err|
                    break :result switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.InvalidInput => .{ .message = "Invalid search input" },
                    };
                const granted = job.policy.grants.tools;
                const entries = try Runtime.searchEntries(scratch, m.shared, granted);
                const bytes = sdk_search.run(scratch, entries, request) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidInput => unreachable,
                };
                if (!job.charge(bytes.len, false)) break :result .{ .message = "Limit" };
                break :result .{ .value = bytes };
            };
            try m.answer(node, call.id, result);
            return true;
        }

        fn waits(m: *Machine, job: *Job) bool {
            const shared = m.shared;
            shared.mutex.lockUncancelable(shared.io);
            defer shared.mutex.unlock(shared.io);
            assert(job.shared == shared);
            return shared.lazy(job.policy) or shared.reaches(job.policy);
        }

        fn interpret(m: *Machine, node: *Node, call: Call, lang: script.Language) (Error || Io.Cancelable)!bool {
            const job = node.job;
            const gpa = m.shared.allocator;
            var owned: ?[]const u8 = null;
            defer if (owned) |bytes| gpa.free(bytes);
            const result: Answer = result: {
                m.shared.acquire(job.policy) catch |err| break :result Job.refusal(err);
                defer m.shared.release();
                // The script borrows from the waiting cell, as a child cell would.
                const caller: Caller = .{ .lender = .{ .cell = &node.cell.raw.? }, .depth = job.policy.depth };
                const run = switch (lang) {
                    .py => job.python(call.input, caller),
                    .sh => job.sh(call.input, caller),
                };
                const bytes = run catch |err| break :result Job.refusal(err);
                owned = bytes;
                if (!job.charge(bytes.len, false)) break :result .{ .message = "Limit" };
                break :result .{ .value = bytes };
            };
            try m.answer(node, call.id, result);
            return true;
        }

        // The call waits on the host's backend answers and runs again when they land.
        fn wait(m: *Machine, node: *Node, call: Call, op: ?guest.Action) Error!void {
            const gpa = m.shared.allocator;
            const load = try gpa.create(Load);
            errdefer gpa.destroy(load);
            const name = try gpa.dupe(u8, call.tool);
            errdefer gpa.free(name);
            const input = try gpa.dupe(u8, call.input);
            errdefer gpa.free(input);
            load.* = .{ .op = op, .tool = name, .input = input };
            try m.issue(node, call.id, .{ .load = load }, .load);
        }

        fn tool(m: *Machine, node: *Node, call: Call, handler: Action) (Error || Io.Cancelable)!bool {
            const gpa = m.shared.allocator;
            const job = node.job;
            const grant = try gpa.create(Grant);
            grant.* = .{};
            const kind: Flight.Kind = .{ .tool = grant };
            // A leaf comes from a script one level below the cell, so its handler sits two
            // levels below, and the depth bound counts the script's level too.
            const leaf = call.id >= first_leaf;
            if (leaf and job.policy.depth + 1 >= max_depth) {
                m.free(.{ .token = 0, .node = null, .id = 0, .kind = kind });
                try m.answer(node, call.id, Job.refusal(error.Limit));
                return true;
            }
            m.shared.acquire(job.policy) catch |err| {
                m.free(.{ .token = 0, .node = null, .id = 0, .kind = kind });
                try m.answer(node, call.id, Job.refusal(err));
                return true;
            };
            job.invocation(&grant.policy) catch |err| {
                m.shared.release();
                m.free(.{ .token = 0, .node = null, .id = 0, .kind = kind });
                try m.answer(node, call.id, Job.refusal(err));
                return true;
            };
            grant.live = true;
            grant.policy.depth += @intFromBool(leaf);
            errdefer m.free(.{ .token = 0, .node = null, .id = 0, .kind = kind });
            grant.tool = try gpa.dupe(u8, call.tool);
            grant.input = try gpa.dupe(u8, call.input);
            grant.operation = try m.operation(gpa, node, call.id);
            grant.policy.operation = if (grant.operation.len == 0)
                .{}
            else
                .{ .prefix = grant.operation, .count = &grant.nested };
            var view = grant.policy.borrow();
            view.fs.metered = true;
            try m.issue(node, call.id, kind, .{ .tool = .{ .action = handler, .invocation = .{
                .runtime = view,
                .id = call.id,
                .name = grant.tool,
                .input = grant.input,
                .omitted = call.omitted,
                .operation_id = grant.operation,
                .allocator = gpa,
            } } });
            return false;
        }

        // A nested `js.exec` runs as a child job. Its host calls reach the owner like the root's.
        fn spawn(m: *Machine, node: *Node, call: Call, frame: ?*const Checkpoint) (Error || Io.Cancelable)!bool {
            const gpa = m.shared.allocator;
            const parent = node.job;
            var arena = Arena.init(gpa);
            const request = parent.requestFor(arena.allocator(), call.input) catch |err| {
                arena.deinit();
                if (frame != null) return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidSnapshot;
                try m.answer(node, call.id, Job.refusal(err));
                return true;
            };
            const child = gpa.create(Child) catch |err| {
                arena.deinit();
                return err;
            };
            child.* = .{ .arena = arena, .policy = request.child, .job = undefined, .cell = undefined };
            // Admission already reserved the call. Only the child advances the depth.
            assert(child.policy.depth < 16);
            child.policy.depth += 1;
            child.policy.meter = parent.policy.meter orelse &parent.meter;
            child.policy.parent_tree = parent.meter.tree orelse parent.policy.parent_tree;
            child.job = .{
                .shared = m.shared,
                .policy = &child.policy,
                .inputs = .{ .context = request.context, .bytes = request.bytes },
            };
            var adopted = false;
            defer if (!adopted) {
                child.arena.deinit();
                gpa.destroy(child);
            };
            // The child's Node file changes take IDs under the call it answers.
            child.policy.scope = try m.operation(child.arena.allocator(), node, call.id);
            if (frame) |saved| {
                try child.restore(saved);
            } else {
                const ending = child.job.open(request.source, &child.cell) catch |err| {
                    switch (err) {
                        error.Canceled, error.Storage, error.Uncertain, error.Corrupt, error.OwnershipLost => |e| return e,
                        else => try m.answer(node, call.id, Job.refusal(err)),
                    }
                    return true;
                };
                if (ending) |stop| {
                    var stopped: Outcome = .stopped(gpa, stop);
                    defer stopped.deinit();
                    try m.respond(node, call.id, &stopped);
                    return true;
                }
                child.cell.setManual(m.loop != null and node.cell.manual);
                child.cell.timers = node.cell.timers;
            }
            errdefer if (!adopted) child.cell.deinit();
            try m.nodes.ensureUnusedCapacity(gpa, 1);
            try m.flights.ensureUnusedCapacity(gpa, 1);
            const kid = try gpa.create(Node);
            child.cell.job = &child.job;
            kid.* = .{
                .job = &child.job,
                .cell = &child.cell,
                .outcome = .{ .arena = .init(gpa) },
                .parent = node,
                .call = call.id,
                .child = child,
            };
            m.nodes.appendAssumeCapacity(kid);
            const flight: Flight = .{ .token = m.nextToken(), .node = node, .id = call.id, .kind = .{ .child = kid } };
            m.flights.appendAssumeCapacity(flight);
            adopted = true;
            if (frame) |saved| try saved.recover(kid);
            return false;
        }

        // The parent reads the child's result in JavaScript's spelling, charged as a reply.
        fn respond(m: *Machine, node: *Node, id: u32, outcome: *const Outcome) Error!void {
            var encoded = Io.Writer.Allocating.init(m.shared.allocator);
            defer encoded.deinit();
            outcome.write(&encoded.writer) catch return error.OutOfMemory;
            const text = encoded.written();
            assert(text.len != 0);
            if (!node.job.charge(text.len, false)) return m.answer(node, id, .{ .message = "Limit" });
            try m.answer(node, id, .{ .value = text });
        }

        // H4: a job's end ends its open calls, and its children end with it.
        fn end(m: *Machine, node: *Node) Error!void {
            assert(!node.done);
            node.done = true;
            node.queued.clearRetainingCapacity();
            for (m.flights.items) |*flight| {
                if (flight.node != node) continue;
                flight.node = null;
                if (flight.kind == .tool) m.retire(flight.kind.tool);
            }
            if (node.broken) return;
            const state = node.cell.state();
            try node.outcome.keep(state, node.job);
            try node.outcome.end(state, node.job.stop);
        }

        // Cancel the children of ended jobs, then answer each live parent and free the child.
        fn sweep(m: *Machine) Error!void {
            for (m.nodes.items[1..]) |node| {
                if (node.done or !node.parent.?.done) continue;
                node.job.stop = .cancelled;
                try m.end(node);
            }
            var i = m.nodes.items.len;
            while (i > 1) {
                i -= 1;
                const node = m.nodes.items[i];
                if (!node.done) continue;
                _ = m.nodes.orderedRemove(i);
                defer m.destroy(node);
                const at = for (m.flights.items, 0..) |flight, f| {
                    if (flight.kind == .child and flight.kind.child == node) break f;
                } else unreachable;
                _ = m.flights.orderedRemove(at);
                const parent = node.parent.?;
                if (parent.done) continue;
                if (node.broken) {
                    try m.answer(parent, node.call, .{ .message = "Tool failed" });
                } else try m.respond(parent, node.call, &node.outcome);
            }
        }

        fn fetch(m: *Machine, node: *Node, call: Call) (Error || Io.Cancelable)!bool {
            const gpa = m.shared.allocator;
            const job = node.job;
            m.shared.acquire(job.policy) catch |err| {
                try m.answer(node, call.id, Job.refusal(err));
                return true;
            };
            const state = gpa.create(Fetch) catch |err| {
                m.shared.release();
                return err;
            };
            state.* = .{ .arena = .init(gpa) };
            const scratch = state.arena.allocator();
            const url: ?[]const u8 = url: {
                const request = std.json.parseFromSliceLeaky(std.json.Value, scratch, call.input, .{}) catch
                    break :url null;
                if (request != .object) break :url null;
                const field = request.object.get("url") orelse break :url null;
                if (field != .string) break :url null;
                break :url field.string;
            };
            state.url = url orelse return m.fetched(node, call.id, state, .{ .message = "Denied" });
            state.record = job.receipts();
            return m.hop(node, call.id, state);
        }

        fn effect(state: *const Fetch) journal.Effect {
            const r = state.record.?;
            return .{ .run = r.run, .sequence = r.sequence, .hop = state.hop, .url = state.url };
        }

        // Each hop passes the grant before the transport sees it. A claimed hop goes out once.
        fn hop(m: *Machine, node: *Node, id: u32, state: *Fetch) (Error || Io.Cancelable)!bool {
            const scratch = state.arena.allocator();
            while (state.hop < net.max_hops) {
                if (!net.granted(state.url, node.job.policy.grants.net))
                    return m.fetched(node, id, state, .{ .message = "Denied" });
                const r = state.record orelse {
                    try m.issue(node, id, .{ .fetch = state }, .{ .fetch = state.url });
                    return false;
                };
                // The runtime's lock orders receipt commits with file commits on one head.
                const claimed = claimed: {
                    const shared = m.shared;
                    shared.mutex.lockUncancelable(shared.io);
                    defer shared.mutex.unlock(shared.io);
                    break :claimed journal.claim(r.owner, scratch, effect(state));
                };
                const saved = switch (claimed) {
                    .fresh => {
                        try m.issue(node, id, .{ .fetch = state }, .{ .fetch = state.url });
                        return false;
                    },
                    .saved => |saved| saved,
                    .conflict => return m.fetched(node, id, state, .{ .message = "Conflict" }),
                    .limit => return m.fetched(node, id, state, .{ .message = "Limit" }),
                    .uncertain => return m.fetched(node, id, state, .{ .message = "Uncertain" }),
                    // A newer owner claimed the head, so this hop never left.
                    .fenced => return m.fetched(node, id, state, .{ .message = "OwnershipLost" }),
                };
                if (try m.follow(state, saved)) |final| return m.fetched(node, id, state, final);
            }
            return m.fetched(node, id, state, .{ .message = "Denied" });
        }

        // A redirect moves to the next hop. Any other reply is the guest's response.
        fn follow(m: *Machine, state: *Fetch, outcome: journal.Outcome) Error!?Answer {
            _ = m;
            const scratch = state.arena.allocator();
            if (outcome.location) |location| {
                state.url = net.resolve(scratch, state.url, location) catch |err| return Job.refusal(err);
                state.hop += 1;
                return null;
            }
            const value = net.reply(scratch, outcome.status, outcome.body) catch |err|
                return Job.refusal(err);
            return .{ .value = value };
        }

        // The reply to a hop is saved before the guest sees it.
        fn landed(
            m: *Machine,
            node: *Node,
            id: u32,
            state: *Fetch,
            reply_fetched: Network.Reply,
        ) (Error || Io.Cancelable)!void {
            const gpa = m.shared.allocator;
            const response = switch (reply_fetched) {
                .message => |text| {
                    _ = try m.fetched(node, id, state, .{ .message = text });
                    return;
                },
                .response => |response| response,
            };
            defer gpa.free(response.body);
            defer gpa.free(response.location);
            const scratch = state.arena.allocator();
            const moved = net.redirect(response.status) and response.location.len != 0;
            if (!moved and response.body.len > net.max_body) {
                _ = try m.fetched(node, id, state, .{ .message = "Limit" });
                return;
            }
            const outcome: journal.Outcome = .{
                .status = response.status,
                .location = if (moved) try scratch.dupe(u8, response.location) else null,
                .body = if (moved) "" else try scratch.dupe(u8, response.body),
            };
            if (state.record) |r| {
                const shared = m.shared;
                shared.mutex.lockUncancelable(shared.io);
                const saved = journal.finish(r.owner, scratch, effect(state), outcome);
                shared.mutex.unlock(shared.io);
                if (!saved) {
                    _ = try m.fetched(node, id, state, .{ .message = "Uncertain" });
                    return;
                }
            }
            if (try m.follow(state, outcome)) |final| {
                _ = try m.fetched(node, id, state, final);
                return;
            }
            _ = try m.hop(node, id, state);
        }

        fn fetched(m: *Machine, node: *Node, id: u32, state: *Fetch, reply_answer: Answer) (Error || Io.Cancelable)!bool {
            defer m.drop(state);
            var result = reply_answer;
            if (result == .value and !node.job.charge(result.value.len, false))
                result = .{ .message = "Limit" };
            try m.answer(node, id, result);
            return true;
        }
    };
};
