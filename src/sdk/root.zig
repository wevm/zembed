//! Host-facing cells over the cell run protocol. The backend owns execution and snapshots.
//! The host owns tool calls, timer deadlines and any effects it commits from a report.
//! Command views enforce kernel K1 at admission and request K5 cancellation between polls.
const std = @import("std");
const backend = @import("backend");
const recovery = @import("recovery.zig");
const volume = @import("files");
const python_vm = @import("python_vm");
const shell = @import("shell");
const stored_shell = @import("stored_shell.zig");
const utility_jobs = @import("utility_jobs");
const forks = @import("forks.zig");
pub const Mount = @import("mount.zig");
pub const kernel = @import("kernel");
const planner = @import("network");
const wire = @import("net_kernel");
const NetworkJob = wire.Driver(kernel, *const Os.Network);
pub const Net = @import("net.zig");
pub const stores = @import("stores.zig");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Arena = std.heap.ArenaAllocator;
const max_pending = 256;
const max_output = 16 << 20;

/// Unset fields inherit the program limit, then the machine ceiling.
pub const Limits = struct {
    memory_bytes: ?u64 = null,
    /// Zero inherits the ceiling. Each check adds 10,000 fuel to the initial 10,000.
    max_checks: ?u64 = null,
    /// Zero means no slicing. A program slice bounds the interval between stops.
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

/// Trusted providers for one workspace. Their context and slices must outlive every cell.
/// Web and Node images use these providers. No process environment or filesystem leaks in.
pub const Sandbox = struct {
    context: ?*anyopaque = null,
    cwd: ?[]const u8 = null,
    env: []const Variable = &.{},
    /// Read one Nanocode request and write its JSON reply, or return false to deny it.
    /// The provider must confine symlinks and directory entries to the virtual workspace.
    /// The request and writer last only for this call.
    fs: ?*const fn (?*anyopaque, std.json.Value, *Io.Writer) bool = null,
    read: []const []const u8 = &.{},
    write: []const []const u8 = &.{},
    clock: ?Clock = null,
    random: ?Number = null,
    bytes: ?*const fn (?*anyopaque, []u8) bool = null,
    /// A custom image's synchronous string exchange. Write a JSON string or deny the request.
    exchange: ?*const fn (?*anyopaque, []const u8, *Io.Writer) bool = null,

    pub const Variable = struct { name: []const u8, value: []const u8 };
    pub const Number = *const fn (?*anyopaque) f64;
    /// Wall and monotonic clocks measure milliseconds.
    pub const Clock = struct { wall: Number, monotonic: Number };
};

/// Omitted grants inherit. Empty lists and false remove access. No grant adds a provider.
pub const Grants = struct {
    env: ?[]const []const u8 = null,
    read: ?[]const []const u8 = null,
    write: ?[]const []const u8 = null,
    clock: bool = true,
    random: bool = true,
    bytes: bool = true,
    exchange: bool = true,
};

// The VM keeps this address across moves of the SDK cell. Only JSON crosses the bridge.
const Adapter = struct {
    allocator: Allocator,
    sandbox: Sandbox,
    grants: Grants,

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
        self.answer(gpa, request[0], request[1], &writer) catch return 0;
        return @intCast(writer.buffered().len);
    }

    fn answer(
        self: Adapter,
        gpa: Allocator,
        op: []const u8,
        input: std.json.Value,
        out: *Io.Writer,
    ) !void {
        const s = self.sandbox;
        const grants = self.grants;
        if (eql(op, "fs")) return self.workspace(input, out);
        if (eql(op, "exchange")) {
            const exchange = s.exchange orelse return error.Denied;
            if (!grants.exchange or input != .string) return error.Denied;
            if (!exchange(s.context, input.string, out)) return error.Denied;
            return;
        }
        if (eql(op, "bytes")) {
            if (!grants.bytes or input != .integer or input.integer < 0) return error.Denied;
            if (input.integer > out.buffer.len / 2) return error.Denied;
            const fill = s.bytes orelse return error.Denied;
            const bytes = try gpa.alloc(u8, @intCast(input.integer));
            if (!fill(s.context, bytes)) return error.Denied;
            return std.json.Stringify.value(bytes, .{ .emit_strings_as_arrays = true }, out);
        }
        if (input != .null) return error.Denied;
        if (eql(op, "policy")) return std.json.Stringify.value(.{
            .clock = grants.clock and s.clock != null,
            .random = grants.random and s.random != null,
        }, .{}, out);
        if (eql(op, "info")) {
            try out.print("{{\"connected\":{},\"env\":{{", .{s.fs != null});
            var comma = false;
            for (s.env) |entry| {
                if (grants.env) |names| {
                    for (names) |name| {
                        if (eql(name, entry.name)) break;
                    } else continue;
                }
                if (comma) try out.writeByte(',');
                try out.print("{f}:{f}", .{
                    std.json.fmt(entry.name, .{}),
                    std.json.fmt(entry.value, .{}),
                });
                comma = true;
            }
            try out.writeByte('}');
            if (s.cwd) |cwd| {
                if (valid(cwd)) try out.print(",\"cwd\":{f}", .{std.json.fmt(cwd, .{})});
            }
            return out.writeByte('}');
        }
        const number = if (eql(op, "random") and grants.random) blk: {
            const random = s.random orelse return error.Denied;
            const n = random(s.context);
            if (n < 0 or n >= 1) return error.Denied;
            break :blk n;
        } else blk: {
            if (!grants.clock) return error.Denied;
            const clock = s.clock orelse return error.Denied;
            if (eql(op, "wall")) break :blk clock.wall(s.context);
            if (eql(op, "monotonic")) break :blk clock.monotonic(s.context);
            return error.Denied;
        };
        if (!std.math.isFinite(number)) return error.Denied;
        try out.print("{d}", .{number});
    }

    fn workspace(self: Adapter, input: std.json.Value, out: *Io.Writer) !void {
        const s = self.sandbox;
        const provider = s.fs orelse return error.Denied;
        const op = try field(input, "op");
        const rename = eql(op, "rename");
        const path = try field(input, if (rename) "from" else "path");
        if (eql(op, "read") or eql(op, "list")) {
            if (!allowed(s.read, self.grants.read, path)) {
                // Traversal needs virtual ancestors, never a listing of their siblings.
                if (eql(op, "read") and valid(path) and
                    (ancestor(s.read, self.grants.read, path) or
                        ancestor(s.write, self.grants.write, path)))
                    return out.writeAll("{\"kind\":\"dir\"}");
                return out.writeAll("{\"kind\":\"none\",\"entries\":[]}");
            }
        } else {
            if (!rename and !eql(op, "write") and !eql(op, "append") and
                !eql(op, "mkdir") and !eql(op, "remove")) return error.Denied;
            if (!allowed(s.write, self.grants.write, path)) return error.Denied;
            if (rename and !allowed(s.write, self.grants.write, try field(input, "to")))
                return error.Denied;
        }
        if (!provider(s.context, input, out)) return error.Denied;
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
        if (std.mem.findAny(u8, path, "\x00\\") != null) return false;
        var parts = std.mem.splitScalar(u8, path[1..], '/');
        while (parts.next()) |part| {
            if (part.len == 0 or eql(part, ".") or eql(part, "..")) return false;
        }
        return true;
    }

    fn allowed(roots: []const []const u8, grant: ?[]const []const u8, path: []const u8) bool {
        if (under(&.{"/tmp"}, path)) return false;
        if (!valid(path)) return false;
        return under(roots, path) and (grant == null or under(grant.?, path));
    }

    fn ancestor(roots: []const []const u8, grant: ?[]const []const u8, path: []const u8) bool {
        for (roots) |root| {
            if (!valid(root) or !under(&.{path}, root)) continue;
            if (grant == null or under(grant.?, root)) return true;
        }
        for (grant orelse return false) |root| {
            if (valid(root) and under(&.{path}, root) and under(roots, root)) return true;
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

pub const Language = backend.Language;
pub const Status = backend.State;
pub const Error = backend.Error || error{
    CapabilityDenied,
    Closed,
    InvalidJson,
    InvalidReport,
    InvalidSnapshot,
    Limit,
    ReportLimit,
    SessionUnavailable,
    TimerLimit,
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
};
pub const Image = struct { data_url: []const u8, detail: []const u8 };
pub const Output = union(enum) { text: []const u8, image: Image };
/// Select all session effects or one kind of call, output or state change.
pub const EventKind = enum { all, image, store, text, timer, timer_cleared, tool, yield };
pub const Event = union(enum) {
    call: Call,
    output: Output,
    store: Stored,
    cleared: u32,
    yield,

    fn kind(event: Event) EventKind {
        return switch (event) {
            .call => |call| if (call.timer_ms != null) .timer else .tool,
            .output => |item| switch (item) {
                .image => .image,
                .text => .text,
            },
            .store => .store,
            .cleared => .timer_cleared,
            .yield => .yield,
        };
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
    @"error": ?Failure = null,
};

pub const Options = struct {
    source: []const u8,
    /// JSON metadata for ALL_TOOLS, independent of the compiled source.
    all_tools: []const u8 = "[]",
    language: Language = .js,
    limits: Limits = .{},
    stored: []const Stored = &.{},
    /// Room for writes in addition to the initial values.
    storage_bytes: ?u32 = null,
    /// A manual cell borrows these restrictions until deinit.
    sandbox: Grants = .{},
};

/// The host, grants and memory stay fixed for the life of the session.
pub const SessionOptions = struct {
    all_tools: []const u8 = "[]",
    limits: Limits = .{},
    stored: []const Stored = &.{},
    storage_bytes: ?u32 = null,
    host: ?Host = null,
    sandbox: Grants = .{},
};

pub const TurnOptions = struct {
    source: []const u8,
    language: Language = .js,
    limits: struct { max_checks: ?u64 = null, slice: ?u64 = null } = .{},
    /// Only `exec` dispatches tools and events. A turn can narrow the session host.
    host: ?Host = null,
};

const CellContext = struct {
    allocator: Allocator,
    shared: *Os.Shared,
    config: Config = .{},

    const Config = struct {
        host: Host = .{},
        sandbox: ?Sandbox = null,
        limits: Limits = .{},
        storage_bytes: ?u32 = null,
        max_report_bytes: u32 = 16 << 20,
        restore_memory_bytes: ?u64 = null,
    };

    fn check(runtime: CellContext) Error!void {
        if (runtime.shared.closed.isSet()) return error.Closed;
        if (!runtime.shared.has_js) return error.CapabilityDenied;
        if (runtime.config.limits.max_checks == 0) return error.Limit;
    }

    fn scope(runtime: CellContext, request: ?Host) Error!Host {
        const allowed = runtime.config.host;
        const host = request orelse return allowed;
        if (host.tool != null and host.tool != allowed.tool) return error.CapabilityDenied;
        if (host.on_event != null and host.on_event != allowed.on_event)
            return error.CapabilityDenied;
        if (host.tool != null or host.on_event != null) {
            if (host.context != allowed.context) return error.CapabilityDenied;
        }
        return host;
    }

    fn create(
        runtime: CellContext,
        options: SessionOptions,
        first: ?TurnOptions,
    ) Error!Cell {
        try runtime.check();
        var scoped = runtime;
        const base = runtime.config;
        scoped.config.host = try runtime.scope(options.host);
        const room = options.storage_bytes orelse base.storage_bytes orelse 1 << 20;
        const storage = @min(room, base.storage_bytes orelse room);
        const limits = try base.limits.effective(options.limits);
        if (options.limits.max_checks != null) scoped.config.limits.max_checks = limits.max_checks;
        scoped.config.limits.slice = limits.slice;
        const gpa = runtime.allocator;
        for (options.stored) |entry| {
            if (!std.unicode.utf8ValidateSlice(entry.key)) return error.InvalidJson;
            if (!try std.json.validate(gpa, entry.value)) return error.InvalidJson;
        }
        if (!try std.json.validate(gpa, options.all_tools)) return error.InvalidJson;
        const context = try gpa.print(
            "{{\"ordered\":true,\"room\":{d},\"stored\":{f},\"all_tools\":{s}}}",
            .{ storage, std.json.fmt(options.stored, .{}), options.all_tools },
        );
        defer gpa.free(context);
        var cell = try Cell.init(scoped, try backend.Cell.open(limits), options.sandbox);
        errdefer cell.deinit();
        if (first) |turn| {
            try cell.update(cell.raw.startWithLanguage(context, turn.source, turn.language));
        } else {
            if (cell.raw.initSession(context) != .done) return error.SessionUnavailable;
            cell.current.status = .done;
        }
        return cell;
    }

    fn thaw(runtime: CellContext, snapshot: []const u8, grants: Grants, session: bool) Error!Cell {
        try runtime.check();
        const limits = try runtime.config.limits.effective(.{
            .memory_bytes = runtime.config.restore_memory_bytes,
            .max_checks = 0,
        });
        const raw = if (session)
            try backend.Cell.thawSession(limits, snapshot)
        else
            try backend.Cell.thaw(limits, snapshot);
        var cell = try Cell.init(runtime, raw, grants);
        errdefer cell.deinit();
        // Thaw recovers both halves of the unspent budget, including a paused slice.
        const vm = cell.raw.vm;
        vm.fuel = @min(vm.fuel, cell.raw.fuel);
        vm.fuel_overdraft = @min(vm.fuel_overdraft, cell.raw.fuel - vm.fuel);
        cell.raw.run.slice = Limits.cap(cell.raw.run.slice, limits.slice);
        assert(vm.fuel + vm.fuel_overdraft <= cell.raw.fuel);
        switch (cell.raw.run.phase) {
            .waiting => {
                if (!cell.raw.writeWaiting()) return error.InvalidReport;
                try cell.update(.waiting);
                cell.current.events = &.{};
            },
            .paused => cell.recover_pending = true,
            .done => if (session) {
                cell.current.status = .done;
            } else return error.InvalidSnapshot,
            else => return error.InvalidSnapshot,
        }
        return cell;
    }

    fn drive(cell: *Cell, host: Host, run: *Os.Run) (Error || Io.Cancelable)!Result {
        const runtime = cell.runtime;
        const io = run.shared.io;
        var driver = try Driver.init(runtime, io, host);
        defer driver.deinit();
        run.attach(&driver.wake);
        defer run.detach();
        var result: Result = .{ .arena = .init(runtime.allocator) };
        errdefer result.deinit();
        var budget: u32 = max_output;
        steps: while (true) {
            try io.checkCancel();
            const current = cell.state();
            if (cell.raw.session) {
                if (run.shared.closed.isSet()) return error.Canceled;
            } else if (!run.admit(current.events)) break;
            for (current.events) |event| {
                if (run.session) |session| session.emit(event);
                if (host.on_event) |notify| try notify(host.context, event);
                switch (event) {
                    .output => |item| if (!try result.append(item, &budget)) {
                        run.status = .{ .limited = .output_bytes };
                        result.status = .failed;
                        result.@"error" = .{ .message = "Output exceeds 16 MiB." };
                        break :steps;
                    },
                    .store => |entry| try result.store(entry),
                    else => {},
                }
            }
            switch (current.status) {
                .paused => try cell.proceed(),
                .waiting => {
                    if (current.pending.len > max_pending) {
                        run.status = .{ .limited = .operations };
                        result.status = .failed;
                        result.@"error" = .{ .message = "More than 256 pending calls." };
                        break;
                    }
                    try driver.step(cell, run);
                },
                .done, .failed => {
                    result.status = current.status;
                    if (current.@"error") |failure| {
                        const text = failure.stack orelse failure.message;
                        result.@"error" = .from(try result.arena.allocator().dupe(u8, text));
                    }
                    break;
                },
            }
        }
        result.output = result.items.items;
        result.stored = result.entries.items;
        return result;
    }
};

pub const Sessions = struct {
    runtime: CellContext,

    /// The caller owns the session. The machine and grant slices must outlive it.
    pub fn create(self: Sessions, options: SessionOptions) Error!Session {
        return .{ .cell = try self.runtime.create(options, null) };
    }

    /// Restore under the same or tighter runtime policy. The session copies the snapshot.
    /// Use `current` to settle outstanding calls without dispatching them again.
    pub fn restore(self: Sessions, snapshot: []const u8) Error!Session {
        return self.restoreScoped(snapshot, .{
            .read = &.{},
            .write = &.{},
            .env = &.{},
            .bytes = false,
            .exchange = false,
        });
    }

    /// Rebind grants from the host's authenticated journal.
    pub fn restoreScoped(self: Sessions, snapshot: []const u8, grants: Grants) Error!Session {
        return .{ .cell = try self.runtime.thaw(snapshot, grants, true) };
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
        try self.cell.runtime.check();
        if (self.listeners.items.len == std.math.maxInt(u32)) return error.Limit;
        if (self.next_id == std.math.maxInt(u64)) return error.Limit;
        const id = self.next_id;
        try self.listeners.append(self.cell.runtime.allocator, .{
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
        self.listeners.deinit(self.cell.runtime.allocator);
        self.cell.deinit();
        self.* = undefined;
    }

    /// Drive one turn. The caller owns the result, including only this turn's writes.
    pub fn exec(self: *Session, options: TurnOptions) (Error || Io.Cancelable)!Result {
        const shared = self.cell.runtime.shared;
        try shared.io.checkCancel();
        const host = try self.cell.runtime.scope(options.host);
        try self.begin(options, true);
        // The automatic driver owns the session even across host callbacks. On cancellation
        // or a driver failure, only an explicit restore can recover the previous checkpoint.
        self.unavailable = true;
        var run: Os.Run = .{
            .shared = shared,
            .session = self,
            .tools = shared.js.scoped.policy().grants.host_tools,
        };
        const result = try CellContext.drive(&self.cell, host, &run);
        if (result.status == self.cell.current.status and self.cell.raw.run.phase == .done)
            self.unavailable = false;
        return result;
    }

    /// The turn borrows the session until the next turn or session deinit.
    pub fn spawn(self: *Session, options: TurnOptions) Error!Turn {
        _ = try self.cell.runtime.scope(options.host);
        try self.begin(options, false);
        return .{ .session = self, .generation = self.generation };
    }

    fn begin(self: *Session, options: TurnOptions, automatic: bool) Error!void {
        const cell = &self.cell;
        try cell.runtime.check();
        if (self.unavailable or cell.raw.run.phase != .done) return error.SessionUnavailable;
        const caps = cell.runtime.config.limits;
        const limits = try caps.effective(.{
            .max_checks = options.limits.max_checks,
            .slice = options.limits.slice,
        });
        const slice = if (automatic and limits.slice == 0) 10_000 else limits.slice;
        const status = cell.raw.turn(
            options.source,
            options.language,
            limits.max_checks,
            slice,
        ) orelse return error.SessionUnavailable;
        self.generation += 1;
        while (cell.calls.items.len != 0) cell.remove(@intCast(cell.calls.items.len - 1));
        cell.recover_pending = false;
        errdefer self.unavailable = true;
        try cell.update(status);
    }

    /// Return the manual turn at a pause or wait, including after restore.
    pub fn current(self: *Session) ?Turn {
        if (self.unavailable) return null;
        return switch (self.cell.current.status) {
            .waiting, .paused => .{ .session = self, .generation = self.generation },
            .failed, .done => null,
        };
    }

    /// Write an idle session or an active manual turn. The caller flushes the writer.
    pub fn snapshot(self: *Session, writer: *Io.Writer) Io.Writer.Error!void {
        if (self.cell.runtime.shared.closed.isSet()) return error.WriteFailed;
        if (self.unavailable) return error.WriteFailed;
        if (self.cell.raw.run.phase != .done and self.current() == null) return error.WriteFailed;
        try self.cell.raw.snapshot(writer);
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

    fn cell(self: Turn) Error!*Cell {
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

pub const Cell = struct {
    runtime: CellContext,
    raw: backend.Cell,
    scratch: Arena,
    calls: std.ArrayList(Call) = .empty,
    current: State = .{ .status = .paused },
    recover_pending: bool = false,
    adapter: ?*Adapter = null,

    fn init(runtime: CellContext, raw: backend.Cell, grants: Grants) Error!Cell {
        var cell: Cell = .{ .runtime = runtime, .raw = raw, .scratch = .init(runtime.allocator) };
        errdefer cell.deinit();
        if (runtime.config.sandbox) |sandbox| {
            const adapter = try runtime.allocator.create(Adapter);
            adapter.* = .{ .allocator = runtime.allocator, .sandbox = sandbox, .grants = grants };
            cell.adapter = adapter;
            cell.raw.setHost(adapter, Adapter.call);
        }
        return cell;
    }

    pub fn deinit(cell: *Cell) void {
        while (cell.calls.items.len != 0) cell.remove(@intCast(cell.calls.items.len - 1));
        cell.calls.deinit(cell.runtime.allocator);
        cell.scratch.deinit();
        cell.raw.close();
        if (cell.adapter) |adapter| cell.runtime.allocator.destroy(adapter);
        cell.* = undefined;
    }

    /// The cell owns these slices until the next step or deinit. After a report error only
    /// deinit remains valid. Invalid JSON, unknown calls and wrong phases do not advance it.
    pub fn state(cell: *const Cell) State {
        return cell.current;
    }

    pub const Resolution = struct { id: u32, value: []const u8 = "null" };
    pub const Rejection = struct { id: u32, message: []const u8 };

    /// Settles one call with a JSON value. A timer needs only its id.
    pub fn resolve(cell: *Cell, answer: Resolution) Error!void {
        if (!try std.json.validate(cell.runtime.allocator, answer.value)) return error.InvalidJson;
        try cell.settle(answer.id, answer.value, false);
    }

    /// Rejects one tool promise with a plain error message.
    pub fn reject(cell: *Cell, answer: Rejection) Error!void {
        if (!std.unicode.utf8ValidateSlice(answer.message)) return error.InvalidJson;
        const gpa = cell.runtime.allocator;
        const value = try std.json.Stringify.valueAlloc(gpa, answer.message, .{});
        defer gpa.free(value);
        try cell.settle(answer.id, value, true);
    }

    pub fn proceed(cell: *Cell) Error!void {
        try cell.runtime.check();
        try cell.update(try cell.raw.proceed());
    }

    /// Writes only the backend snapshot. The caller owns and flushes the writer.
    pub fn snapshot(cell: *Cell, writer: *Io.Writer) Io.Writer.Error!void {
        if (cell.runtime.shared.closed.isSet()) return error.WriteFailed;
        if (cell.current.status != .paused and cell.current.status != .waiting)
            return error.WriteFailed;
        try cell.raw.snapshot(writer);
    }

    fn settle(cell: *Cell, id: u32, value: []const u8, failed: bool) Error!void {
        try cell.runtime.check();
        if (cell.current.status != .waiting) return error.UnknownCall;
        const index = cell.find(id) orelse return error.UnknownCall;
        const status = try cell.raw.resolve(id, value, failed);
        cell.remove(index);
        try cell.update(status);
    }

    fn find(cell: *const Cell, id: u32) ?u32 {
        for (cell.calls.items, 0..) |call, i| if (call.id == id) return @intCast(i);
        return null;
    }

    fn remove(cell: *Cell, index: u32) void {
        assert(index < cell.calls.items.len);
        const call = cell.calls.orderedRemove(index);
        cell.runtime.allocator.free(call.tool);
        cell.runtime.allocator.free(call.input);
    }

    // Workers borrow these strings until settlement, even across intervening reports.
    fn remember(cell: *Cell, call: Call) Error!void {
        const gpa = cell.runtime.allocator;
        const tool = try gpa.dupe(u8, call.tool);
        errdefer gpa.free(tool);
        const input = try gpa.dupe(u8, call.input);
        errdefer gpa.free(input);
        try cell.calls.append(gpa, .{
            .id = call.id,
            .tool = tool,
            .input = input,
            .omitted = call.omitted,
            .timer_ms = call.timer_ms,
        });
    }

    fn update(cell: *Cell, status: Status) Error!void {
        _ = cell.scratch.reset(.retain_capacity);
        cell.current = .{ .status = status };
        // A pause leaves the previous report in the backend buffer.
        if (status == .paused) {
            cell.current.pending = cell.calls.items;
            return;
        }
        const report = try cell.readReport();
        cell.current.events = try report.events(cell.scratch.allocator());
        if (report.@"error") |text| cell.current.@"error" = .from(text);
        if (status != .waiting) return;

        if (cell.recover_pending) {
            // The VM cannot enumerate waiters in the middle of an instruction.
            if (!cell.raw.writeWaiting()) return error.InvalidReport;
            const waiting = try cell.readReport();
            for (waiting.calls) |call| try cell.remember(try call.decode());
            cell.recover_pending = false;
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
        if (cell.calls.items.len == 0) {
            cell.current.status = .failed;
            cell.current.@"error" = .{ .message = "The cell waits without a pending call." };
        }
        cell.current.pending = cell.calls.items;
    }

    fn readReport(cell: *Cell) Error!Report {
        const bytes = cell.raw.report();
        if (bytes.len > cell.runtime.config.max_report_bytes) return error.ReportLimit;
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
    yield: bool = false,
    order: ?[]const u8 = null,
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
        type: enum { text, image },
        text: ?[]const u8 = null,
        image_url: ?[]const u8 = null,
        detail: ?[]const u8 = null,

        fn decode(item: Item) Error!Output {
            return switch (item.type) {
                .text => .{ .text = item.text orelse return error.InvalidReport },
                .image => .{ .image = .{
                    .data_url = item.image_url orelse return error.InvalidReport,
                    .detail = item.detail orelse return error.InvalidReport,
                } },
            };
        }
    };

    fn events(report: Report, gpa: Allocator) Error![]const Event {
        const lengths = [_]u32{
            @intCast(report.calls.len),   @intCast(report.output.len), @intCast(report.stores.len),
            @intCast(report.cleared.len),
            if (report.order) |order|
                @intCast(std.mem.countScalar(u8, order, 'y'))
            else
                @intFromBool(report.yield),
        };
        const tags = "costy";
        var total: u32 = 0;
        for (lengths) |length| total += length;
        const order = report.order orelse blk: {
            const grouped = try gpa.alloc(u8, total);
            var offset: u32 = 0;
            for (lengths, tags) |length, tag| {
                @memset(grouped[offset..][0..length], tag);
                offset += length;
            }
            assert(offset == total);
            break :blk grouped;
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

pub const Host = struct {
    context: ?*anyopaque = null,
    /// Tools may run concurrently. They must honor cancellation through the supplied I/O.
    tool: ?*const fn (?*anyopaque, Io, Call) Io.Cancelable!Answer = null,
    /// The control thread delivers each event once. Event slices last through this call.
    on_event: ?*const fn (?*anyopaque, Event) Io.Cancelable!void = null,
};

/// Owns output and this turn's writes until `deinit`. The last write wins for each key.
pub const Result = struct {
    status: Status = .done,
    output: []const Output = &.{},
    stored: []const Stored = &.{},
    @"error": ?Failure = null,
    arena: Arena,
    items: std.ArrayList(Output) = .empty,
    entries: std.ArrayList(Stored) = .empty,
    keys: std.StringHashMapUnmanaged(u32) = .empty,

    pub fn deinit(result: *Result) void {
        result.arena.deinit();
        result.* = undefined;
    }

    fn append(result: *Result, item: Output, budget: *u32) Error!bool {
        const amount = @max(1, switch (item) {
            .text => |text| text.len,
            .image => |image| image.data_url.len,
        });
        if (amount > budget.*) return false;
        budget.* -= @intCast(amount);
        const gpa = result.arena.allocator();
        try result.items.append(gpa, switch (item) {
            .text => |text| .{ .text = try gpa.dupe(u8, text) },
            .image => |image| .{ .image = .{
                .data_url = try gpa.dupe(u8, image.data_url),
                .detail = try gpa.dupe(u8, image.detail),
            } },
        });
        return true;
    }

    fn store(result: *Result, entry: Stored) Error!void {
        const gpa = result.arena.allocator();
        const value = try gpa.dupe(u8, entry.value);
        const slot = try result.keys.getOrPut(gpa, entry.key);
        if (slot.found_existing) {
            assert(slot.value_ptr.* < result.entries.items.len);
            result.entries.items[slot.value_ptr.*].value = value;
            return;
        }
        slot.key_ptr.* = try gpa.dupe(u8, entry.key);
        slot.value_ptr.* = @intCast(result.entries.items.len);
        try result.entries.append(gpa, .{ .key = slot.key_ptr.*, .value = value });
        assert(result.keys.count() == result.entries.items.len);
    }
};

// Workers publish one answer per live tool. Only the control thread touches the cell.
// Timers share one deadline wait, so a cleared timer never occupies a worker.
const Driver = struct {
    gpa: Allocator,
    io: Io,
    host: Host,
    workers: Io.Group = .init,
    wake: Io.Event = .unset,
    answers: Io.Queue(Completion),
    buffer: []Completion,
    timers: std.ArrayList(Timer) = .empty,

    const Timer = struct { id: u32, deadline: Io.Clock.Timestamp };
    const Completion = struct { id: u32, answer: Io.Cancelable!Answer, owned: ?[]const u8 };

    fn init(runtime: CellContext, io: Io, host: Host) Error!Driver {
        const buffer = try runtime.allocator.alloc(Completion, max_pending);
        return .{
            .gpa = runtime.allocator,
            .io = io,
            .host = host,
            .answers = .init(buffer),
            .buffer = buffer,
        };
    }

    fn deinit(driver: *Driver) void {
        driver.workers.cancel(driver.io);
        var pending: [1]Completion = undefined;
        while ((driver.answers.getUncancelable(driver.io, &pending, 0) catch unreachable) != 0) {
            if (pending[0].owned) |bytes| driver.gpa.free(bytes);
        }
        driver.gpa.free(driver.buffer);
        driver.timers.deinit(driver.gpa);
    }

    fn invoke(driver: *Driver, run: *Os.Run, call: Call) Io.Cancelable!void {
        assert(call.timer_ms == null);
        var owned: ?[]const u8 = null;
        const answer = if (run.fetch(call))
            run.get(call, &owned)
        else
            driver.host.tool.?(driver.host.context, driver.io, call);
        driver.answers.putOneUncancelable(driver.io, .{
            .id = call.id,
            .answer = answer,
            .owned = owned,
        }) catch unreachable;
        driver.wake.set(driver.io);
    }

    fn step(driver: *Driver, cell: *Cell, run: *Os.Run) (Error || Io.Cancelable)!void {
        assert(cell.current.status == .waiting);
        assert(cell.calls.items.len != 0);
        var i: u32 = 0;
        while (i < driver.timers.items.len) {
            if (cell.find(driver.timers.items[i].id) == null) {
                _ = driver.timers.orderedRemove(i);
            } else i += 1;
        }
        for (cell.current.events) |event| {
            if (event != .call) continue;
            const index = cell.find(event.call.id) orelse continue;
            const call = cell.calls.items[index];
            if (call.timer_ms) |delay| {
                try driver.timers.append(driver.gpa, .{
                    .id = call.id,
                    .deadline = .fromNow(driver.io, .{
                        .clock = .awake,
                        .raw = .fromMilliseconds(delay),
                    }),
                });
            } else if (run.fetch(call) or (driver.host.tool != null and run.callback(call))) {
                driver.workers.async(driver.io, invoke, .{ driver, run, call });
            }
        }
        if (cell.raw.session) {
            for (cell.current.pending) |call| {
                if (call.timer_ms != null) continue;
                if (driver.host.tool != null and run.callback(call)) continue;
                const message = try driver.gpa.print("Unknown tool: {s}", .{call.tool});
                defer driver.gpa.free(message);
                return cell.reject(.{ .id = call.id, .message = message });
            }
        }
        var next: ?Timer = null;
        for (driver.timers.items) |timer| {
            if (next == null or timer.deadline.compare(.lt, next.?.deadline)) next = timer;
        }
        const timeout: Io.Timeout = if (next) |timer| .{ .deadline = timer.deadline } else .none;
        while (true) {
            // Reset before reading the queue. A worker that races the read sets it again.
            driver.wake.reset();
            if (run.shared.closed.isSet()) return;
            var ready: [1]Completion = undefined;
            const n = driver.answers.get(driver.io, &ready, 0) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Closed => unreachable,
            };
            if (n != 0) {
                const id = ready[0].id;
                defer if (ready[0].owned) |bytes| driver.gpa.free(bytes);
                return switch (try ready[0].answer) {
                    .value => |value| cell.resolve(.{ .id = id, .value = value }),
                    .message => |message| cell.reject(.{ .id = id, .message = message }),
                };
            }
            driver.wake.waitTimeout(driver.io, timeout) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Timeout => return cell.resolve(.{ .id = next.?.id }),
            };
        }
    }
};

/// Install a named tool registry. The machine copies the names and borrows the callback context.
pub fn javascript(program: Os.JavaScriptOptions) Os.Program {
    return .{ .js = program };
}

/// Install a private tree at /work without a host filesystem or interpreter.
pub fn fs() Os.Program {
    return .fs;
}

/// Install the Python interpreter without granting file access.
pub fn python() Os.Program {
    return .py;
}

/// Install the private shell and direct utility commands without exposing the fs methods.
pub fn sh() Os.Program {
    return .sh;
}

/// Register a trusted command. The owner copies its name and borrows its context.
pub fn command(program: kernel.Program) Os.Program {
    return .{ .command = program };
}

/// Register a network utility without granting a host, a method or an effect identity.
pub fn network(name: []const u8) Os.Program {
    return .{ .command = .{ .name = name, .run = NetworkJob.run } };
}

/// A machine owns its programs. Only the owner can create sessions and restore snapshots.
/// Close requests cancellation. Await active calls before deinit, which invalidates all borrows.
pub const Os = struct {
    owner: *Shared,
    id: ?[]const u8,
    js: *const JavaScript,
    fs: *const Files,
    sh: *const Shell,
    command: *const Command,
    net: *const Network,
    capabilities: Capabilities,

    pub const Store = stores.Store;
    pub const JobStore = recovery.Store;
    pub const MemoryStore = recovery.MemoryStore;
    pub const StoredOwner = recovery.Owner;

    /// Create a new stored machine. The store must outlive the owner.
    pub fn createStored(
        gpa: Allocator,
        io: Io,
        options: StoredOwner.Create,
    ) recovery.Error!StoredOwner {
        return StoredOwner.open(gpa, io, options, null);
    }

    /// Claim a stored machine. The store supplies the checkpoint, not the caller's grants.
    /// Only explicit takeover replaces a live owner. The store must outlive the owner.
    pub fn restoreStored(
        gpa: Allocator,
        io: Io,
        options: StoredOwner.Restore,
    ) recovery.Error!StoredOwner {
        return StoredOwner.open(gpa, io, .{
            .store = options.store,
            .id = options.id,
            .grants = options.grants,
            .fuel = options.fuel,
        }, options.takeover);
    }

    const Names = []const []const u8;
    const Admission = Error || volume.storage.Error || kernel.Error;
    const Shared = struct {
        allocator: Allocator,
        arena: Arena,
        io: Io,
        host: Host,
        transport: ?Net.Host,
        requests: std.atomic.Value(u32) = .init(0),
        js: JavaScript,
        has_js: bool,
        commands: []const kernel.Program,
        tree: ?volume.Volume = null,
        stored: ?*stores.Owner = null,
        identity: [16]u8 = @splat(0),
        shell_scratch: std.atomic.Value(?*stored_shell.Scratch) = .init(null),
        mutex: Io.Mutex = .init,
        closed: Io.Event = .unset,
        active: std.DoublyLinkedList = .{},
    };

    pub const Program = union(enum) { js: JavaScriptOptions, fs, py, sh, command: kernel.Program };
    pub const Permissions = struct {
        read: Names = &.{},
        write: Names = &.{},
        net: Names = &.{},
        /// Lend each command job its own monotonic timer.
        clock: bool = false,
    };
    pub const Seed = struct { path: []const u8, data: []const u8 };

    /// One Zig dispatch function serves the named tools. The machine borrows provider data.
    pub const JavaScriptOptions = struct {
        tools: Names = &.{},
        context: ?*anyopaque = null,
        tool: ?*const fn (?*anyopaque, Io, Call) Io.Cancelable!Answer = null,
        /// Only manual cells and sessions use these options. Fresh runs stay isolated.
        sandbox: ?Sandbox = null,
        limits: Limits = .{},
        storage_bytes: ?u32 = null,
        max_report_bytes: u32 = 16 << 20,
        restore_memory_bytes: ?u64 = null,
        on_event: ?*const fn (?*anyopaque, Event) Io.Cancelable!void = null,
    };
    pub const Capabilities = struct {
        languages: Names,
        host_tools: Names,
        commands: Names,
        net: Net.Capabilities = .{},
    };
    pub const Budget = struct {
        fuel: ?u64 = null,
        memory_bytes: ?u32 = null,
        pipe_bytes: ?u32 = null,
        output_bytes: ?u32 = null,
        io_bytes: ?u64 = null,
        /// Absolute ceiling on fresh hops across this owner's views and jobs.
        network_requests: ?u32 = null,
        /// Total delay per job in milliseconds. The default and maximum are one day.
        timer_ms: ?u32 = null,
    };
    /// Each omitted list inherits its parent. An empty list disables that category.
    pub const Scope = struct {
        mount: ?Mount.Grants = null,
        cwd: ?[]const u8 = null,
        permissions: ?Permissions = null,
        programs: ?Names = null,
        tools: ?Names = null,
        limits: Budget = .{},
    };
    pub const Create = struct {
        mount: ?Mount.Options = null,
        /// The host owns the store. Only private files and edit receipts survive restore.
        store: ?*Store = null,
        id: ?[]const u8 = null,
        programs: []const Program = &.{},
        net: ?Net.Host = null,
        files: []const Seed = &.{},
        cwd: ?[]const u8 = null,
        permissions: ?Permissions = null,
        limits: Budget = .{},
    };
    pub const Exec = struct {
        source: []const u8,
        network_id: ?[]const u8 = null,
        programs: ?Names = null,
        tools: ?Names = null,
        limits: Budget = .{},
    };
    pub const Outcome = union(enum) {
        exited: u8,
        cancelled,
        failed: enum { guest, permission_denied },
        limited: enum { fuel, memory_bytes, operations, output_bytes },
    };
    pub const Receipt = struct {
        status: Outcome,
        output: []const Output = &.{},
        arena: Arena,

        pub fn deinit(self: *Receipt) void {
            self.arena.deinit();
            self.* = undefined;
        }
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

    fn copy(gpa: Allocator, names: Names) Admission!Names {
        const owned = try gpa.alloc([]const u8, names.len);
        for (names, 0..) |name, i| owned[i] = try gpa.dupe(u8, name);
        return owned;
    }

    /// The allocator and I/O implementation must outlive this owner and all active runs.
    pub fn create(gpa: Allocator, io: Io, options: Create) Admission!Os {
        return install(gpa, io, options, true, false);
    }

    /// Claim a stored private volume. JavaScript starts fresh, without replaying any work.
    pub fn restore(gpa: Allocator, io: Io, options: Create) Admission!Os {
        return install(gpa, io, options, true, true);
    }

    /// Install only explicit programs. An empty list grants neither files nor JavaScript.
    pub fn createLite(gpa: Allocator, io: Io, options: Create) Admission!Os {
        return install(gpa, io, options, false, false);
    }

    pub fn restoreLite(gpa: Allocator, io: Io, options: Create) Admission!Os {
        return install(gpa, io, options, false, true);
    }

    fn freeze(shared: *Shared, programs: []const Program, has_shell: bool) Admission!Names {
        const gpa = shared.arena.allocator();
        var count: u32 = if (has_shell) utility_jobs.names.len else 0;
        for (programs) |entry| {
            if (entry == .command) count = std.math.add(u32, count, 1) catch return error.Limit;
        }
        const commands = try gpa.alloc(kernel.Program, count);
        const names = try gpa.alloc([]const u8, count);
        var i: u32 = 0;
        for (programs) |entry| {
            if (entry == .sh) {
                for (utility_jobs.names) |name| {
                    names[i] = name;
                    commands[i] = utility_jobs.program(name);
                    i += 1;
                }
                continue;
            }
            if (entry != .command) continue;
            const name = entry.command.name;
            if (entry.command.run == NetworkJob.run and (!wire.supports(name) or entry.command.portable))
                return error.Unsupported;
            // A scope name must never grant both a utility and a trusted command.
            if (contains(&.{ "js", "fs", "py", "sh" }, name)) return error.Unsupported;
            if (has_shell and shell.registered(name)) return error.Unsupported;
            names[i] = try gpa.dupe(u8, name);
            commands[i] = entry.command;
            commands[i].name = names[i];
            i += 1;
        }
        assert(i == count);
        assert(names.len == commands.len);
        try validate(names);
        shared.commands = commands;
        return names;
    }

    fn install(gpa: Allocator, io: Io, options: Create, defaults: bool, claim: bool) Admission!Os {
        if (claim and options.files.len != 0) return error.Unsupported;
        if ((claim or options.id != null) and options.store == null) return error.Unsupported;
        // Only private files and fresh JavaScript belong to the authenticated file owner.
        if (options.store != null) {
            if (options.mount != null or options.net != null) return error.Unsupported;
            for (options.programs) |entry| switch (entry) {
                .fs, .js => {},
                else => return error.Unsupported,
            };
            if (options.permissions) |p| {
                if (p.net.len != 0 or contains(p.read, "/tmp") or contains(p.write, "/tmp"))
                    return error.Unsupported;
            }
        }
        var js: ?JavaScriptOptions = null;
        var files = false;
        var has_py = false;
        var has_shell = false;
        for (options.programs) |entry| switch (entry) {
            .sh => if (has_shell) return error.Unsupported else {
                has_shell = true;
            },
            .command => {},
            .js => |opts| if (js != null) return error.Unsupported else {
                js = opts;
            },
            .fs => if (files) return error.Unsupported else {
                files = true;
            },
            .py => if (has_py) return error.Unsupported else {
                has_py = true;
            },
        };
        if (defaults) {
            if (js == null) js = .{};
            files = true;
        }
        const workspace = files or has_shell;
        if (!workspace and options.files.len != 0) return error.Unsupported;
        if (!files and (options.mount != null or options.store != null)) return error.Unsupported;
        const program = js orelse JavaScriptOptions{};
        try validate(program.tools);
        if (program.tools.len != 0 and program.tool == null) return error.Unsupported;
        const shared = try gpa.create(Shared);
        errdefer gpa.destroy(shared);
        shared.* = .{
            .allocator = gpa,
            .arena = .init(gpa),
            .io = io,
            .host = .{ .tool = program.tool, .context = program.context },
            .transport = options.net,
            .js = undefined,
            .has_js = js != null,
            .commands = &.{},
        };
        errdefer shared.arena.deinit();
        errdefer if (shared.tree) |*tree| tree.deinit();
        var stored: ?*stores.Owner = null;
        errdefer if (stored) |store| store.deinit();
        if (workspace) {
            io.random(&shared.identity);
            shared.tree = .init(gpa);
            for (options.files) |seed| _ = try shared.tree.?.apply(.{}, .{
                .op = .seed,
                .path = seed.path,
                .a = seed.data,
            });
            if (options.store) |store| {
                var read: [volume.max_roots]u8 = undefined;
                var write: [volume.max_roots]u8 = undefined;
                var access: volume.Access = .{ .cwd = options.cwd orelse "/work" };
                if (options.permissions) |p| {
                    access.read = try Policy.roots(&read, p.read);
                    access.write = try Policy.roots(&write, p.write);
                }
                stored = try stores.Owner.open(
                    gpa,
                    store,
                    options.id orelse "default",
                    shared.identity,
                    access,
                    &shared.tree.?,
                    claim,
                );
                shared.identity = stored.?.image.machine;
            }
        }
        const arena = shared.arena.allocator();
        const hosts = if (options.permissions) |p| p.net else &.{};
        if (hosts.len > 256) return error.Limit;
        try validate(hosts);
        for (hosts) |name| if (!planner.validHost(name)) return error.Unsupported;
        var methods: Names = &.{};
        var tools = try copy(arena, program.tools);
        if (shared.transport) |*host| {
            if (host.binding.len == 0 or contains(tools, "fetch")) return error.Unsupported;
            host.binding = try arena.dupe(u8, host.binding);
            const verbs = try Policy.subset(&.{ "GET", "HEAD", "POST", "PUT" }, host.methods);
            host.methods = try copy(arena, verbs);
            if (hosts.len != 0) methods = host.methods;
            if (js != null and contains(methods, "GET")) {
                tools = try std.mem.concat(arena, []const u8, &.{ tools, &.{"fetch"} });
            }
        }
        const ceiling: Policy = .{
            .shared = shared,
            .network_requests = options.limits.network_requests orelse 1024,
            .clock = if (options.permissions) |p| p.clock else false,
            .files = files,
            .python_installed = has_py,
            .live = if (options.mount) |m| try m.owned(shared.arena.allocator()) else null,
            .grants = .{
                .commands = try freeze(shared, options.programs, has_shell),
                .languages = languages(js != null, has_py, has_shell),
                .host_tools = tools,
                .net = .{ .hosts = hosts, .methods = methods },
            },
        };
        const root = try ceiling.view(.{
            .limits = options.limits,
            .cwd = options.cwd,
            .permissions = options.permissions,
        });
        shared.js = configure(root.js, program);
        if (stored) |store| try store.publish();
        shared.stored = stored;
        return .{
            .id = if (shared.stored) |store| store.id else null,
            .js = &shared.js,
            .fs = root.fs,
            .sh = root.sh,
            .command = root.command,
            .net = root.net,
            .capabilities = root.capabilities,
            .owner = shared,
        };
    }

    fn configure(scoped: *const Scoped, program: JavaScriptOptions) JavaScript {
        const policy = scoped.policy();
        const shared = policy.shared;
        // Cell.budget adds an interval. Zero means unbounded, so reject it on cell entry.
        const checks = (policy.limits.fuel / 10_000) -| 1;
        var limits = program.limits;
        limits.max_checks = @min(checks, Limits.cap(limits.max_checks orelse 0, checks));
        const memory = policy.limits.memory_bytes;
        limits.memory_bytes = @min(memory, limits.memory_bytes orelse memory);
        var host = shared.host;
        host.on_event = program.on_event;
        return .{
            .scoped = scoped,
            .session = .{ .runtime = .{
                .allocator = shared.allocator,
                .shared = shared,
                .config = .{
                    .host = host,
                    .sandbox = program.sandbox,
                    .limits = limits,
                    .storage_bytes = program.storage_bytes,
                    .max_report_bytes = program.max_report_bytes,
                    .restore_memory_bytes = program.restore_memory_bytes,
                },
            } },
        };
    }

    /// The owner retains each view's grants until deinit. Views have no close operation.
    pub fn scope(self: Os, options: Scope) Admission!View {
        return self.js.scoped.policy().view(options);
    }

    /// Claim a fresh epoch on the configured worker. Installation alone never calls it.
    pub fn mount(self: Os) Mount.Error!*const Mount.Session {
        return self.js.scoped.policy().claim();
    }

    /// The interpreter borrows this owner's policy until deinit.
    pub fn py(self: Os) *const Python {
        return @ptrCast(self.js.scoped);
    }

    pub const Changes = forks.Changes;
    const Origin = struct { parent: [16]u8, base: []const u8, machine: Os };

    /// A branch owns a separate private filesystem and no host capabilities.
    pub const Branch = struct {
        handle: *opaque {},
        fs: *const Files,

        fn origin(self: Branch) *Origin {
            return @ptrCast(@alignCast(self.handle));
        }

        pub fn scope(self: Branch, options: Scope) Admission!View {
            return self.origin().machine.scope(options);
        }

        pub fn diff(self: Branch) Admission!Changes {
            const source = self.origin();
            const shared = source.machine.owner;
            shared.mutex.lockUncancelable(shared.io);
            defer shared.mutex.unlock(shared.io);
            if (shared.closed.isSet()) return error.Closed;
            const access = source.machine.fs.policy().access;
            const data = try volume.forks.encode(&shared.tree.?, access, source.base);
            errdefer shared.allocator.free(data);
            return forks.init(shared.allocator, source.parent, data);
        }

        pub fn close(self: Branch) void {
            self.origin().machine.close();
        }

        pub fn deinit(self: *Branch) void {
            const source = self.origin();
            const gpa = source.machine.owner.allocator;
            source.machine.deinit();
            gpa.free(source.base);
            gpa.destroy(source);
            self.* = undefined;
        }
    };

    /// Copy the published names under the owner lock. The branch may outlive its parent.
    pub fn fork(self: Os) Admission!Branch {
        const shared = self.owner;
        const policy = self.fs.policy();
        const gpa = shared.allocator;
        shared.mutex.lockUncancelable(shared.io);
        defer shared.mutex.unlock(shared.io);
        if (shared.closed.isSet()) return error.Closed;
        if (!policy.files) return error.Denied;
        if (shared.stored) |store| try store.current();
        const base = try volume.forks.encode(&shared.tree.?, policy.access, null);
        errdefer gpa.free(base);
        var machine = try createLite(gpa, shared.io, .{
            .programs = &.{.fs},
        });
        errdefer machine.deinit();
        try volume.forks.load(&machine.owner.tree.?, base);
        const arena = machine.owner.arena.allocator();
        const child = try arena.create(Policy);
        child.* = machine.fs.policy().*;
        child.limits = policy.limits;
        child.timer_ms = policy.timer_ms;
        child.network_requests = 0;
        child.access = .{
            .cwd = try arena.dupe(u8, policy.access.cwd),
            .read = try arena.dupe(u8, policy.access.read),
            .write = try arena.dupe(u8, policy.access.write),
        };
        machine.fs = @ptrCast(child);
        machine.owner.js.scoped = @ptrCast(child);
        const source = try gpa.create(Origin);
        source.* = .{ .machine = machine, .base = base, .parent = shared.identity };
        return .{ .handle = @ptrCast(source), .fs = machine.fs };
    }

    /// Publish one frozen review or return conflict without changing the parent.
    pub fn apply(self: Os, options: struct {
        changes: Changes,
        /// Retry the same stored review with the same stream and sequence.
        request: ?volume.storage.Request = null,
    }) Admission!forks.Status {
        const shared = self.owner;
        shared.mutex.lockUncancelable(shared.io);
        defer shared.mutex.unlock(shared.io);
        if (shared.closed.isSet()) return error.Closed;
        const policy = self.fs.policy();
        if (!policy.files) return error.Denied;
        if (shared.active.first != null) return error.Unsupported;
        return forks.publish(&shared.tree.?, policy.access, shared.identity, options.changes, shared.stored, options.request);
    }

    pub fn close(self: Os) void {
        const shared = self.owner;
        shared.mutex.lockUncancelable(shared.io);
        defer shared.mutex.unlock(shared.io);
        if (shared.closed.isSet()) return;
        shared.closed.set(shared.io);
        var node = shared.active.first;
        while (node) |n| : (node = n.next) {
            const run: *Run = @alignCast(@fieldParentPtr("node", n));
            assert(run.shared == shared);
            run.wake.set(shared.io);
        }
    }

    pub fn deinit(self: *Os) void {
        const shared = self.owner;
        self.close();
        assert(shared.active.first == null);
        assert(shared.active.last == null);
        if (shared.shell_scratch.load(.acquire)) |scratch| shared.allocator.destroy(scratch);
        if (shared.stored) |store| store.deinit();
        if (shared.tree) |*tree| tree.deinit();
        shared.arena.deinit();
        shared.allocator.destroy(shared);
        self.* = undefined;
    }

    pub const View = struct {
        fs: *const Files,
        net: *const Network,
        js: *const Scoped,
        sh: *const Shell,
        command: *const Command,
        capabilities: Capabilities,

        pub fn scope(self: View, options: Scope) Admission!View {
            return self.js.policy().view(options);
        }

        pub fn mount(self: View) Mount.Error!*const Mount.Session {
            return self.js.policy().claim();
        }

        /// The interpreter borrows this view's policy until the owner calls deinit.
        pub fn py(self: View) *const Python {
            return @ptrCast(self.js);
        }
    };

    fn languages(js: bool, has_py: bool, has_shell: bool) Names {
        if (has_shell) {
            if (js) return if (has_py) &.{ "js", "py", "sh" } else &.{ "js", "sh" };
            return if (has_py) &.{ "py", "sh" } else &.{"sh"};
        }
        if (js) return if (has_py) &.{ "js", "py" } else &.{"js"};
        return if (has_py) &.{"py"} else &.{};
    }

    /// The owner serializes private operations and releases its lock across live waits.
    pub const Shell = opaque {
        pub const Script = struct { source: []const u8 };
        const ShellError = shell.Error || Mount.Error;
        pub const Output = stored_shell.Output;

        /// Publish one list checkpoint. A terminal result belongs to the caller until deinit.
        pub fn advance(self: *const Shell, options: stored_shell.Options) stored_shell.Error!?Shell.Output {
            const policy: *const Policy = @ptrCast(@alignCast(self));
            if (!policy.files or !contains(policy.grants.languages, "sh")) return error.Denied;
            return stored_shell.advance(policy, options);
        }

        /// The caller owns the report until deinit. Inspection never borrows the tree.
        pub fn inspect(self: *const Shell, script: Script) ShellError!shell.Inspection {
            return self.call(script, false);
        }

        /// The caller owns both byte streams until deinit.
        pub fn exec(self: *const Shell, script: Script) (ShellError || Python.RunError)!shell.Execution {
            var result = try self.call(script, true);
            errdefer result.deinit();
            if (result.pending() == null) return result;
            const policy: *const Policy = @ptrCast(@alignCast(self));
            const shared = policy.shared;
            var live: Live = .{ .policy = policy };
            defer shared.allocator.free(live.buffer);
            while (result.pending()) |file| {
                if (file.op == .python) {
                    const python_view: *const Python = @ptrCast(policy);
                    var child = try python_view.run(.{ .argv = file.argv, .fuel = file.fuel }, &live);
                    defer child.deinit();
                    shared.mutex.lockUncancelable(shared.io);
                    defer shared.mutex.unlock(shared.io);
                    if (shared.closed.isSet()) return error.Closed;
                    try result.returned(child.code, child.stdout, child.stderr);
                    continue;
                }
                const data = try live.dispatch(switch (file.op) {
                    .python => unreachable,
                    inline else => |op| @field(@FieldType(Mount.Request, "op"), @tagName(op)),
                }, file.path, file.bytes);
                shared.mutex.lockUncancelable(shared.io);
                defer shared.mutex.unlock(shared.io);
                if (shared.closed.isSet()) return error.Closed;
                try result.proceed(data);
            }
            return result;
        }

        // A list and all its interpreters borrow one epoch. Never move the claim after open.
        const Live = struct {
            policy: *const Policy,
            claim: Mount.Claim = undefined,
            session: ?*const Mount.Session = null,
            buffer: []u8 = &.{},

            fn dispatch(
                self: *Live,
                op: @FieldType(Mount.Request, "op"),
                path: []const u8,
                data: []const u8,
            ) Mount.Error![]const u8 {
                const shared = self.policy.shared;
                if (self.session == null) {
                    self.claim = .{
                        .options = self.policy.live orelse return error.Denied,
                        .closed = &shared.closed,
                        .io = shared.io,
                        .epoch = 0,
                    };
                    const limit = self.claim.options.grants.max_bytes;
                    const size = @min(limit, self.policy.limits.memory_bytes);
                    self.buffer = try shared.allocator.alloc(u8, size);
                    self.session = try self.claim.open();
                }
                const session = self.session.?;
                var request: Mount.Request = .{ .id = "", .op = op, .path = path, .bytes = data };
                var key: [16]u8 = undefined;
                if (op == .replace or op == .remove) {
                    shared.io.random(&key);
                    const lookup = std.fmt.bytesToHex(key, .lower);
                    const read: Mount.Request = .{ .id = &lookup, .op = .read, .path = path };
                    if (session.execute(read, self.buffer)) |reply| {
                        request.expected_revision = reply.revision;
                    } else |err| {
                        if (err != error.NotFound) return err;
                        if (op == .remove) return "";
                        request.op = .create;
                    }
                }
                shared.io.random(&key);
                const id = std.fmt.bytesToHex(key, .lower);
                request.id = &id;
                const reply = try session.execute(request, self.buffer);
                if (op == .read or op == .list) return reply.bytes;
                if (op == .replace and !std.mem.eql(u8, reply.bytes, data)) return error.Invalid;
                if (op == .append and !std.mem.endsWith(u8, reply.bytes, data)) return error.Invalid;
                return "";
            }

            fn pythonFile(self: *Live, request: python_vm.Request) Mount.Error!python_vm.Reply {
                const options = self.policy.live orelse return .denied;
                const grants = options.grants;
                const rights: u32 = if (!grants.read) 0 else if (grants.write) 3 else 1;
                // Both write modes need append rights before even a revision lookup.
                switch (@import("mount").check(
                    request.path,
                    @intFromBool(request.kind != .read),
                    rights,
                    @intCast(request.data.len),
                    grants.max_bytes,
                    0,
                )) {
                    0 => {},
                    3 => return error.Limit,
                    else => return .denied,
                }
                const data = self.dispatch(switch (request.kind) {
                    .read => .read,
                    .write => .replace,
                    .append => .append,
                }, request.path, request.data) catch |err| {
                    // A failed claim is a host error even when the worker reports NotFound.
                    if (self.session != null and err == error.NotFound and request.kind == .read)
                        return .missing;
                    return err;
                };
                return Python.fileReply(request.id, data);
            }
        };

        fn call(
            self: *const Shell,
            script: Script,
            comptime execute: bool,
        ) ShellError!shell.Result(execute) {
            const policy: *const Policy = @ptrCast(@alignCast(self));
            const shared = policy.shared;
            shared.mutex.lockUncancelable(shared.io);
            defer shared.mutex.unlock(shared.io);
            if (shared.closed.isSet()) return error.Closed;
            if (!contains(policy.grants.languages, "sh")) return error.Denied;
            return shell.run(shared.allocator, .{
                .source = script.source,
                .rights = if (policy.live) |m| m.grants.rights() else 0,
                .file_grant = policy.files,
                .python = if (contains(policy.grants.languages, "py"))
                    .granted
                else if (policy.python_installed) .denied else .absent,
                .programs = policy.programs,
                .fuel = policy.limits.fuel,
                .memory = policy.limits.memory_bytes,
                .access = policy.access,
                .tree = if (execute and policy.files) &shared.tree.? else null,
            }, execute);
        }
    };

    const Policy = struct {
        shared: *Shared,
        network_requests: u32,
        clock: bool,
        timer_ms: u32 = 86_400_000,
        grants: Capabilities,
        files: bool,
        python_installed: bool = false,
        programs: ?Names = null,
        live: ?Mount.Options = null,
        access: volume.Access = .{},
        limits: kernel.Limits = .{ .fuel = 10_000_000_000, .memory_bytes = 64 << 20 },

        fn claim(self: Policy) Mount.Error!*const Mount.Session {
            const shared = self.shared;
            if (shared.closed.isSet()) return error.Closed;
            const live = self.live orelse return error.Denied;
            if (!live.grants.read) return error.Denied;
            std.debug.assert(self.files);
            const handle = blk: {
                shared.mutex.lockUncancelable(shared.io);
                defer shared.mutex.unlock(shared.io);
                break :blk try shared.arena.allocator().create(Mount.Claim);
            };
            handle.* = .{ .options = live, .closed = &shared.closed, .io = shared.io, .epoch = 0 };
            return handle.open();
        }

        fn subset(allowed: Names, requested: ?Names) Admission!Names {
            const names = requested orelse return allowed;
            try validate(names);
            for (names) |name| if (!contains(allowed, name)) return error.Denied;
            return names;
        }

        fn narrow(self: Policy, options: Scope) Admission!Policy {
            if (self.shared.closed.isSet()) return error.Closed;
            var child = self;
            if (options.programs) |names| {
                try validate(names);
                for (names) |name| {
                    if (self.files and std.mem.eql(u8, name, "fs")) continue;
                    if (contains(self.grants.languages, name)) continue;
                    if (contains(self.grants.commands, name)) continue;
                    if (!contains(self.grants.languages, "sh")) return error.Denied;
                    if (!shell.registered(name)) return error.Denied;
                    if (self.programs) |parent| if (!contains(parent, name)) return error.Denied;
                }
                child.programs = names;
                child.files = contains(names, "fs");
                child.grants.languages = languages(
                    contains(names, "js"),
                    contains(names, "py"),
                    contains(names, "sh"),
                );
            }
            if (!child.files) child.live = null;
            if (options.mount) |requested| {
                const live = if (child.live) |*m| m else return error.Denied;
                live.grants = try live.grants.narrow(requested);
            }
            child.grants.host_tools = try subset(self.grants.host_tools, options.tools);
            child.network_requests = options.limits.network_requests orelse self.network_requests;
            if (child.network_requests > self.network_requests) return error.Limit;
            child.timer_ms = options.limits.timer_ms orelse self.timer_ms;
            if (child.timer_ms > self.timer_ms) return error.Limit;
            inline for (@typeInfo(Budget).@"struct".field_names) |name| {
                if (comptime @hasField(Policy, name)) continue;
                if (@field(options.limits, name)) |value| {
                    if (value > @field(self.limits, name)) return error.Limit;
                    @field(child.limits, name) = value;
                }
            }
            if (child.limits.fuel == 0 or child.limits.pipe_bytes == 0) return error.Limit;
            // The Node image and the collector's reserve exceed 1 MiB before guest code runs.
            if (child.limits.memory_bytes < 2 << 20 and child.grants.languages.len > 0)
                return error.Limit;
            if (options.permissions) |p| {
                if (p.clock and !self.clock) return error.Denied;
                child.clock = p.clock;
                child.limits.scratch_read = contains(p.read, "/tmp");
                child.limits.scratch_write = contains(p.write, "/tmp");
                if (self.shared.stored != null and
                    (child.limits.scratch_read or child.limits.scratch_write))
                    return error.Unsupported;
                if (child.limits.scratch_read and !self.limits.scratch_read) return error.Denied;
                if (child.limits.scratch_write and !self.limits.scratch_write) return error.Denied;
            }
            return child;
        }

        fn derive(self: Policy, gpa: Allocator, options: Scope) Admission!*Policy {
            self.shared.mutex.lockUncancelable(self.shared.io);
            defer self.shared.mutex.unlock(self.shared.io);
            var narrowed = try self.narrow(options);
            if (self.shared.stored) |store| try store.current();
            if (options.programs) |names| {
                const commands = try gpa.alloc([]const u8, names.len);
                var count: u32 = 0;
                for (self.grants.commands) |name| {
                    if (!contains(names, name)) continue;
                    commands[count] = name;
                    count += 1;
                }
                narrowed.grants.commands = commands[0..count];
            }
            if (options.permissions) |p| {
                if (p.net.len > 256) return error.Limit;
                narrowed.grants.net.hosts = try copy(gpa, try subset(self.grants.net.hosts, p.net));
                if (p.net.len == 0) narrowed.grants.net.methods = &.{};
            }
            if (options.cwd != null or options.permissions != null) {
                var read: [volume.max_roots]u8 = undefined;
                var write: [volume.max_roots]u8 = undefined;
                const a = if (options.permissions) |p|
                    try roots(&read, p.read)
                else
                    self.access.read;
                const b = if (options.permissions) |p|
                    try roots(&write, p.write)
                else
                    self.access.write;
                const path = options.cwd orelse self.access.cwd;
                if (self.shared.tree) |*tree| {
                    _ = try tree.apply(self.access, .{
                        .op = .scope,
                        .path = path,
                        .a = a,
                        .b = b,
                    });
                } else if (options.cwd != null or a.len != 0 or b.len != 0) return error.Denied;
                if (options.cwd != null) narrowed.access.cwd = try gpa.dupe(u8, path);
                if (options.permissions != null) {
                    narrowed.access.read = try gpa.dupe(u8, a);
                    narrowed.access.write = try gpa.dupe(u8, b);
                }
            }
            const child = try gpa.create(Policy);
            child.* = narrowed;
            if (options.tools) |names| child.grants.host_tools = try copy(gpa, names);
            if (self.shared.transport != null and child.grants.net.methods.len == 0) {
                const names = child.grants.host_tools;
                if (contains(names, "fetch")) {
                    var keep: std.ArrayList([]const u8) = .empty;
                    for (names) |name| {
                        if (!std.mem.eql(u8, name, "fetch")) try keep.append(gpa, name);
                    }
                    child.grants.host_tools = keep.items;
                }
            }
            if (options.programs) |names| child.programs = try copy(gpa, names);
            assert(child.grants.commands.len <= self.grants.commands.len);
            assert(child.grants.host_tools.len <= self.grants.host_tools.len);
            return child;
        }

        fn view(self: Policy, options: Scope) Admission!View {
            const child = try self.derive(self.shared.arena.allocator(), options);
            return .{
                .js = @ptrCast(child),
                .fs = @ptrCast(child),
                .sh = @ptrCast(child),
                .command = @ptrCast(child),
                .net = @ptrCast(child),
                .capabilities = child.grants,
            };
        }

        fn roots(buf: []u8, names: Names) Admission![]const u8 {
            var out = Io.Writer.fixed(buf);
            for (names) |path| {
                if (std.mem.eql(u8, path, "/tmp")) continue;
                if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null)
                    return error.InvalidPath;
                if (out.buffered().len != 0) out.writeByte(0) catch return error.Limit;
                out.writeAll(path) catch return error.Limit;
            }
            return out.buffered();
        }
    };

    fn validId(id: []const u8) bool {
        if (id.len == 0 or id.len > 240) return false;
        for (id) |c| if (c < 32 or c > 126 or c == '"' or c == '\\') return false;
        return true;
    }

    pub const Command = opaque {
        pub const Request = struct {
            name: []const u8,
            args: Names = &.{},
            stdin: []const u8 = "",
            /// One live exchange shared by all descendants. No ID means no network.
            network_id: ?[]const u8 = null,
        };

        /// The job borrows the owner until Job.deinit. Admission checks arguments without a poll.
        pub fn spawn(self: *const Command, request: Request) Admission!*Job {
            const child: *const Policy = @ptrCast(@alignCast(self));
            const shared = child.shared;
            if (shared.closed.isSet()) return error.Closed;
            var arena = Arena.init(shared.allocator);
            errdefer arena.deinit();
            const gpa = arena.allocator();
            if (request.name.len == 0) return error.Unsupported;
            if (!contains(child.grants.commands, request.name)) {
                for (shared.commands) |entry| {
                    if (std.mem.eql(u8, entry.name, request.name)) return error.Denied;
                }
                return error.NotFound;
            }
            // K1: give descendants only the handlers admitted for this run.
            const id = request.network_id orelse "";
            const enabled = validId(id) and child.grants.net.methods.len != 0;
            const programs = try gpa.alloc(kernel.Program, child.grants.commands.len);
            var count: u32 = 0;
            for (shared.commands) |entry| {
                if (!contains(child.grants.commands, entry.name)) continue;
                if (entry.run == NetworkJob.run and !enabled and std.mem.eql(u8, request.name, entry.name))
                    return error.Denied;
                programs[count] = entry;
                count += 1;
            }
            assert(count > 0);
            assert(programs.len == count);
            const state = try gpa.create(Job.State);
            const key = if (enabled) try gpa.print("[\"{s}\",\"net\"]", .{id}) else null;
            state.* = .{
                .arena = arena,
                .raw = undefined,
                .policy = child,
                .timer = .{
                    .now_ns = 0,
                    .ceiling_ns = @as(u64, child.timer_ms) * std.time.ns_per_ms,
                },
                .key = key,
                .deadline = if (enabled) .fromNow(shared.io, .{
                    .clock = .boot,
                    .raw = .fromSeconds(10),
                }) else null,
            };
            // Admission checks the timer ceiling before the first poll.
            state.raw = kernel.Job.init(shared.allocator, programs, .{
                .name = request.name,
                .args = request.args,
                .stdin = request.stdin,
                .clock = if (child.clock) &state.timer else null,
            }, child.limits) catch |err| switch (err) {
                error.Invalid => return error.Unsupported,
                else => return err,
            };
            return @ptrCast(state);
        }

        /// The receipt owns both streams and survives owner teardown. Release it with deinit.
        pub fn exec(self: *const Command, request: Request) Admission!CommandReceipt {
            const job = try self.spawn(request);
            defer job.deinit();
            const result = job.wait();
            const gpa = job.state().policy.shared.allocator;
            const stdout = try gpa.dupe(u8, result.stdout);
            errdefer gpa.free(stdout);
            return .{
                .allocator = gpa,
                .status = result.status,
                .code = result.code,
                .stdout = stdout,
                .stderr = try gpa.dupe(u8, result.stderr),
                .truncated = result.truncated,
                .fuel = result.fuel,
            };
        }
    };

    pub const CommandReceipt = struct {
        allocator: Allocator,
        status: @FieldType(kernel.Result, "status"),
        code: ?u8,
        stdout: []const u8,
        stderr: []const u8,
        truncated: bool,
        fuel: u64,

        pub fn deinit(self: *CommandReceipt) void {
            self.allocator.free(self.stdout);
            self.allocator.free(self.stderr);
            self.* = undefined;
        }
    };

    /// Wait and cancel return the same terminal result, borrowed until deinit.
    pub const Job = opaque {
        const State = struct {
            arena: Arena,
            raw: *kernel.Job,
            policy: *const Policy,
            timer: kernel.Timer,
            mutex: Io.Mutex = .init,
            key: ?[]const u8,
            deadline: ?Io.Clock.Timestamp,
            used: bool = false,
            cancelled: Io.Event = .unset,

            // Race both stop signals against one deadline. Scheduler delays never spend guest time.
            fn waitTimer(s: *Job.State, wake: u64) error{ConcurrencyUnavailable}!bool {
                const shared = s.policy.shared;
                const io = shared.io;
                assert(s.policy.clock);
                assert(wake > s.timer.now_ns);
                const deadline = Io.Clock.Timestamp.fromNow(io, .{
                    .clock = .boot,
                    .raw = .fromNanoseconds(wake - s.timer.now_ns),
                });
                const Stop = union(enum) { stop: Io.Event.WaitTimeoutError!void };
                var storage: [2]Stop = undefined;
                var race: Io.Select(Stop) = .init(io, &storage);
                defer race.cancelDiscard();
                for ([_]*Io.Event{ &shared.closed, &s.cancelled }) |event| {
                    try race.concurrent(.stop, Io.Event.waitTimeout, .{
                        event, io, .{ .deadline = deadline },
                    });
                }
                const result = race.await() catch {
                    io.recancel();
                    return false;
                };
                result.stop catch |err| switch (err) {
                    error.Canceled => return false,
                    error.Timeout => {
                        s.timer.advance(wake) catch unreachable;
                        return true;
                    },
                };
                return false;
            }

            // Only the utility adapter binds the volume. The kernel serves /tmp independently.
            fn fileRequest(s: *Job.State, slot: u32, file: kernel.File) volume.Error!kernel.Reply {
                const process = &s.raw.image.processes[slot];
                if (s.raw.programs[process.program].run != utility_jobs.poll) return .denied;
                const shared = s.policy.shared;
                if (shared.closed.isSet()) return .denied;
                const tree = if (shared.tree) |*tree| tree else return .denied;
                var request: volume.Request = .{
                    .op = switch (file.kind) {
                        .read => .read,
                        .write => .put,
                        .append => .append,
                        .rename => .rename,
                        .rm => .rm,
                        .list => return .{ .ok = (try tree.list(s.policy.access, file.path)).data },
                    },
                    .path = file.path,
                    .a = file.data,
                    // One extra byte lets complete reject overflow instead of returning a prefix.
                    .end = process.pending_bytes.bytes.len + 1,
                };
                const reply = try tree.apply(s.policy.access, request);
                if (reply.status == .conflict) {
                    assert(request.op == .put);
                    request.op = .overwrite;
                    _ = try tree.apply(s.policy.access, request);
                }
                return .{ .ok = reply.data };
            }
        };

        fn state(self: *Job) *Job.State {
            return @ptrCast(@alignCast(self));
        }

        pub fn wait(self: *Job) kernel.Result {
            const s = self.state();
            const shared = s.policy.shared;
            // K5: close can stop the tree between any two bounded polls.
            while (true) {
                s.mutex.lockUncancelable(shared.io);
                defer s.mutex.unlock(shared.io);
                if (shared.closed.isSet() or s.cancelled.isSet()) return s.raw.cancel();
                var ctx = s.raw.next() orelse {
                    if (s.timer.wake_ns) |wake| {
                        const elapsed = s.waitTimer(wake) catch {
                            s.raw.stop(.failed);
                            return s.raw.wait();
                        };
                        if (!elapsed) return s.raw.cancel();
                        continue;
                    }
                    return s.raw.wait();
                };
                const program = s.raw.programs[s.raw.image.processes[ctx.slot].program];
                if (program.run == NetworkJob.run) {
                    const key = s.key orelse {
                        s.raw.submit(.fail, ctx.used);
                        continue;
                    };
                    var scratch = Arena.init(shared.allocator);
                    defer scratch.deinit();
                    NetworkJob.submit(s.raw, &ctx, .{
                        .net = @ptrCast(s.policy),
                        .arena = scratch.allocator(),
                        .id = key,
                        .deadline = s.deadline.?,
                        .used = &s.used,
                        .cancel = &s.cancelled,
                    }) catch |err| {
                        if (err == error.Canceled and !s.cancelled.isSet()) shared.io.recancel();
                    };
                    continue;
                }
                const action = program.run(&ctx);
                s.raw.submit(action, ctx.used);
                // Keep the volume locked until complete copies the borrowed bytes.
                for (0..s.raw.image.processes.len) |i| {
                    const slot: u32 = @intCast(i);
                    const file = s.raw.pending(slot) orelse continue;
                    shared.mutex.lockUncancelable(shared.io);
                    defer shared.mutex.unlock(shared.io);
                    const reply: kernel.Reply = s.fileRequest(slot, file) catch |err| switch (err) {
                        error.NotFound => .missing,
                        error.Denied, error.InvalidPath => .denied,
                        else => .uncertain,
                    };
                    const resumed = s.raw.complete(slot, file.id, reply);
                    assert(resumed);
                    assert(s.raw.pending(slot) == null);
                }
            }
        }

        pub fn cancel(self: *Job) kernel.Result {
            const s = self.state();
            s.cancelled.set(s.policy.shared.io);
            s.mutex.lockUncancelable(s.policy.shared.io);
            defer s.mutex.unlock(s.policy.shared.io);
            return s.raw.cancel();
        }

        /// Finish all callers before releasing the job and its borrowed streams.
        pub fn deinit(self: *Job) void {
            const s = self.state();
            _ = s.raw.cancel();
            s.raw.deinit();
            var arena = s.arena;
            arena.deinit();
        }
    };

    pub const Network = opaque {
        /// Results borrow from the request, host and caller's arena until its reset.
        pub fn request(self: *const Network, arena: Allocator, options: Net.Request) Net.Error!Net.Response {
            const policy: *const Policy = @ptrCast(@alignCast(self));
            const shared = policy.shared;
            if (shared.closed.isSet()) return error.Closed;
            if (policy.grants.net.hosts.len == 0) return error.Denied;
            if (policy.network_requests == 0 or policy.limits.io_bytes == 0) return error.Limit;
            const driver: Net.Driver = .{
                .host = shared.transport orelse return error.Unsupported,
                .caps = policy.grants.net,
                .io = shared.io,
                .closed = &shared.closed,
                .cancel = options.cancel,
                .requests = &shared.requests,
                .ceiling = policy.network_requests,
            };
            try options.limits.validate();
            var bounded = options;
            bounded.limits.request = @intCast(@min(options.limits.request, policy.limits.io_bytes));
            bounded.limits.response = @intCast(@min(options.limits.response, policy.limits.io_bytes));
            return driver.request(arena, bounded);
        }
    };

    /// Paths borrow from the owner until deinit. Read bytes borrow from the caller's buffer.
    pub const Files = opaque {
        pub const Version = struct { machine: [16]u8, revision: u32 };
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
            mode: enum { create, replace },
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
        pub const Path = struct { path: []const u8 };
        pub const Rename = struct { path: []const u8, to: []const u8 };
        pub const Glob = struct {
            arena: Allocator,
            path: []const u8,
            pattern: []const u8,
            max_entries: u32 = 16384,
            max_bytes: u32 = 64 << 20,
            max_results: u32 = 4096,
        };
        pub const Grep = struct {
            arena: Allocator,
            path: []const u8,
            text: []const u8,
            max_entries: u32 = 16384,
            max_bytes: u32 = 64 << 20,
            max_results: u32 = 4096,
        };
        pub const Match = struct {
            path: []const u8,
            line: u32,
            start_byte: u32,
            end_byte: u32,
        };
        pub const Paths = struct { paths: Names, truncated: bool };
        pub const Matches = struct { matches: []const Match, truncated: bool };
        pub const Patch = struct {
            arena: Allocator,
            path: []const u8,
            if_version: Version,
            patch: []const u8,
        };
        /// A patch can commit several paths. Single-file commits keep their inline path.
        pub const PatchCommit = union(enum) {
            committed: struct { paths: Names, version: Version },
            conflict,
            invalid_patch,
            no_match,
        };

        fn policy(self: *const Files) *const Policy {
            return @ptrCast(@alignCast(self));
        }

        fn call(
            self: *const Files,
            request: volume.Request,
            retry: ?volume.storage.Request,
        ) Admission!volume.Reply {
            const owner = self.policy().shared;
            owner.mutex.lockUncancelable(owner.io);
            defer owner.mutex.unlock(owner.io);
            return self.locked(request, retry);
        }

        fn locked(
            self: *const Files,
            request: volume.Request,
            retry: ?volume.storage.Request,
        ) Admission!volume.Reply {
            const p = self.policy();
            const owner = p.shared;
            if (owner.closed.isSet()) return error.Closed;
            if (!p.files) return error.Denied;
            assert(owner.tree != null);
            if (owner.stored) |store|
                return store.apply(&owner.tree.?, p.access, request, retry);
            if (retry != null) return error.Unsupported;
            return owner.tree.?.apply(p.access, request);
        }

        // The volume produces complete records. Its scratch expires on the next call.
        const Records = struct {
            bytes: []const u8,

            fn number(self: *Records) u32 {
                assert(self.bytes.len >= 4);
                const value = std.mem.readInt(u32, self.bytes[0..4], .little);
                self.bytes = self.bytes[4..];
                return value;
            }

            fn path(self: *Records, arena: Allocator) Admission![]const u8 {
                const size = self.number();
                assert(size <= volume.max_path);
                assert(size <= self.bytes.len);
                const name = try arena.dupe(u8, self.bytes[0..size]);
                self.bytes = self.bytes[size..];
                return name;
            }
        };

        /// The caller's arena owns the path list and each path, independent of this view.
        pub fn glob(self: *const Files, options: Glob) Admission!Paths {
            const owner = self.policy().shared;
            owner.mutex.lockUncancelable(owner.io);
            defer owner.mutex.unlock(owner.io);
            const reply = try self.locked(.{
                .op = .glob,
                .path = options.path,
                .a = options.pattern,
                .revision = options.max_entries,
                .start = options.max_bytes,
                .end = options.max_results,
            }, null);
            assert(reply.count <= options.max_results);
            const paths = try options.arena.alloc([]const u8, reply.count);
            var records: Records = .{ .bytes = reply.data };
            for (paths) |*path| path.* = try records.path(options.arena);
            assert(records.bytes.len == 0);
            return .{ .paths = paths, .truncated = !reply.whole };
        }

        /// The caller's arena owns the matches, including their absolute paths.
        pub fn grep(self: *const Files, options: Grep) Admission!Matches {
            const owner = self.policy().shared;
            owner.mutex.lockUncancelable(owner.io);
            defer owner.mutex.unlock(owner.io);
            const reply = try self.locked(.{
                .op = .grep,
                .path = options.path,
                .a = options.text,
                .revision = options.max_entries,
                .start = options.max_bytes,
                .end = options.max_results,
            }, null);
            assert(reply.count <= options.max_results);
            const matches = try options.arena.alloc(Match, reply.count);
            var records: Records = .{ .bytes = reply.data };
            for (matches) |*match| {
                match.* = .{
                    .path = try records.path(options.arena),
                    .line = records.number(),
                    .start_byte = records.number(),
                    .end_byte = records.number(),
                };
            }
            assert(records.bytes.len == 0);
            return .{ .matches = matches, .truncated = !reply.whole };
        }

        /// The arena owns the list. The machine owns the names until deinit.
        pub fn applyPatch(self: *const Files, options: Patch) Admission!PatchCommit {
            const owner = self.policy().shared;
            owner.mutex.lockUncancelable(owner.io);
            defer owner.mutex.unlock(owner.io);
            // Reserve the largest possible reply before publication. No fallible work follows it.
            const paths = try options.arena.alloc([]const u8, 256);
            const version = options.if_version;
            const reply = try self.locked(.{
                .op = .patch,
                .path = options.path,
                .revision = if (std.mem.eql(u8, &owner.identity, &version.machine))
                    version.revision
                else
                    0,
                .a = options.patch,
            }, null);
            switch (reply.status) {
                .conflict => return .conflict,
                .invalid_patch => return .invalid_patch,
                .no_match => return .no_match,
                .ambiguous => unreachable,
                .ok => {},
            }
            assert(reply.paths.len == reply.count);
            assert(reply.count <= paths.len);
            @memcpy(paths[0..reply.count], reply.paths);
            return .{ .committed = .{
                .paths = paths[0..reply.count],
                .version = .{ .machine = owner.identity, .revision = reply.revision },
            } };
        }

        pub fn rename(self: *const Files, options: Rename) Admission!void {
            _ = try self.call(.{ .op = .rename, .path = options.path, .a = options.to }, null);
        }

        pub fn rm(self: *const Files, options: Path) Admission!void {
            _ = try self.call(.{ .op = .rm, .path = options.path }, null);
        }

        /// The handle borrows this view until close. Close each open and each dup separately.
        pub fn open(self: *const Files, options: Path) Admission!Handle {
            const reply = try self.call(.{ .op = .open, .path = options.path }, null);
            assert(reply.count != 0);
            return .{ .view = self, .id = @fromBackingInt(reply.count) };
        }

        /// Copying a handle does not duplicate it. Closing one copy invalidates all copies.
        pub const Handle = struct {
            view: *const Files,
            id: enum(u32) { _ },

            pub const Range = struct { buffer: []u8, offset: ?u64 = null };

            /// The buffer sets the length and owns the result. An offset leaves the cursor alone.
            pub fn read(self: Handle, options: Range) Admission![]const u8 {
                return options.buffer[0..try self.readInto(options)];
            }

            /// Return the number of bytes copied. Preserve the tail and any positional cursor.
            pub fn readInto(self: Handle, options: Range) Admission!u32 {
                const reply = try self.view.call(.{
                    .op = .read_handle,
                    .path = "",
                    .revision = @backingInt(self.id),
                    .whole = options.offset != null,
                    .start = @intCast(@min(options.offset orelse 0, volume.max_file)),
                    .end = @intCast(@min(options.buffer.len, volume.max_file)),
                    .output = .{ .buffer = options.buffer },
                }, null);
                assert(reply.data.len <= options.buffer.len);
                return @intCast(reply.data.len);
            }

            /// The new handle shares the original cursor but has an independent lifetime.
            pub fn dup(self: Handle) Admission!Handle {
                const reply = try self.view.call(.{
                    .op = .dup,
                    .path = "",
                    .revision = @backingInt(self.id),
                }, null);
                assert(reply.count != 0);
                assert(reply.count != @backingInt(self.id));
                return .{ .view = self.view, .id = @fromBackingInt(reply.count) };
            }

            pub fn close(self: Handle) Admission!void {
                _ = try self.view.call(.{
                    .op = .close,
                    .path = "",
                    .revision = @backingInt(self.id),
                }, null);
            }
        };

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
                        .machine = self.policy().shared.identity,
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

        fn change(
            self: *const Files,
            input: volume.Request,
            file: ?File,
            retry: ?volume.storage.Request,
        ) Admission!Commit {
            const identity = self.policy().shared.identity;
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
                .invalid_patch => unreachable,
            };
        }

        pub fn appendFile(self: *const Files, options: Seed) Admission!Commit {
            return self.change(.{ .op = .append, .path = options.path, .a = options.data }, null, null);
        }

        pub fn writeFile(self: *const Files, options: Write) Admission!Commit {
            return self.change(.{
                .op = if (options.mode == .create) .put else .overwrite,
                .path = options.path,
                .a = options.data,
            }, null, null);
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

    /// Each invocation runs in a new machine with only this view's private file grants.
    pub const Python = opaque {
        const RunError = Admission || Io.Cancelable || python_vm.Error;
        const defaults: python_vm.Options = .{ .argv = &.{} };

        pub const Source = struct {
            source: []const u8,
            stdin: []const u8 = "",
            args: Names = &.{},
            packages: Names = &.{},
            fuel: ?u64 = null,
        };
        pub const Command = struct {
            argv: Names,
            stdin: []const u8 = "",
            packages: Names = &.{},
            fuel: ?u64 = null,
        };
        pub const Execution = struct {
            stdout: []const u8,
            stderr: []const u8,
            code: u8,
            allocator: Allocator,

            pub fn deinit(self: *Execution) void {
                self.allocator.free(self.stdout);
                self.allocator.free(self.stderr);
                self.* = undefined;
            }
        };

        /// Run source as python3 -c. The caller owns both streams until Execution.deinit.
        pub fn exec(self: *const Python, options: Source) RunError!Execution {
            const files: *const Files = @ptrCast(self);
            const policy = files.policy();
            const room = policy.limits.memory_bytes -| @sizeOf(python_vm.Machine);
            if (options.args.len +| 3 > room / @sizeOf([]const u8)) return error.Limit;
            const gpa = policy.shared.allocator;
            const argv = try gpa.alloc([]const u8, options.args.len + 3);
            defer gpa.free(argv);
            argv[0..3].* = .{ "python3", "-c", options.source };
            @memcpy(argv[3..], options.args);
            return self.command(.{
                .argv = argv,
                .stdin = options.stdin,
                .packages = options.packages,
                .fuel = options.fuel,
            });
        }

        /// Include python or python3 in argv. Omitted fuel uses at most ten million units.
        /// The caller owns both streams until Execution.deinit.
        pub fn command(self: *const Python, options: Python.Command) RunError!Execution {
            return self.run(options, null);
        }

        fn run(self: *const Python, options: Python.Command, live: anytype) !Execution {
            const files: *const Files = @ptrCast(self);
            const policy = files.policy();
            const shared = policy.shared;
            if (shared.closed.isSet()) return error.Closed;
            if (!contains(policy.grants.languages, "py")) return error.Denied;
            if (options.argv.len == 0 or !contains(&.{ "python", "python3" }, options.argv[0]))
                return error.Unsupported;
            const fuel = options.fuel orelse @min(defaults.fuel, policy.limits.fuel);
            if (fuel == 0 or fuel > policy.limits.fuel) return error.Limit;
            comptime assert(@sizeOf(python_vm.Machine) <= 4 << 20);
            // Match the Wasm reservation, including the stack and exchange frames.
            if (policy.limits.memory_bytes < 5 << 20) return error.Limit;
            try shared.io.checkCancel();
            const gpa = shared.allocator;
            const machine = try gpa.create(python_vm.Machine);
            defer gpa.destroy(machine);
            try machine.init(.{
                .argv = options.argv,
                .stdin = options.stdin,
                .packages = options.packages,
                .fuel = fuel,
            });
            // Each pause or file request costs fuel. Allow one final stop at zero.
            var stops: u64 = 0;
            while (stops <= fuel) : (stops += 1) {
                try shared.io.checkCancel();
                if (shared.closed.isSet()) return error.Closed;
                switch (machine.run(10_000)) {
                    .paused => continue,
                    .request => |request| {
                        if (@TypeOf(live) != @TypeOf(null) and shell.mountedPath(request.path)) {
                            try machine.@"resume"(request.id, try live.pythonFile(request));
                            continue;
                        }
                        // A read borrows volume pages until resume consumes the reply.
                        shared.mutex.lockUncancelable(shared.io);
                        defer shared.mutex.unlock(shared.io);
                        const reply: python_vm.Reply = fileRequest(files, request) catch |err|
                            switch (err) {
                                error.NotFound => .missing,
                                error.Denied, error.InvalidPath => .denied,
                                error.Closed, error.OutOfMemory, error.Limit => return err,
                                else => .uncertain,
                            };
                        try machine.@"resume"(request.id, reply);
                    },
                    .done => |result| {
                        const stdout = try gpa.dupe(u8, result.stdout);
                        errdefer gpa.free(stdout);
                        return .{
                            .allocator = gpa,
                            .stdout = stdout,
                            .stderr = try gpa.dupe(u8, result.stderr),
                            .code = result.code,
                        };
                    },
                }
            }
            return error.Limit;
        }

        fn fileRequest(files: *const Files, request: python_vm.Request) Admission!python_vm.Reply {
            assert(request.id != 0);
            const capacity = 256 << 10;
            var input: volume.Request = .{
                .op = switch (request.kind) {
                    .read => .read,
                    .write => .put,
                    .append => .append,
                },
                .path = request.path,
                .a = request.data,
                .end = capacity + 1,
            };
            const reply = try files.locked(input, null);
            if (request.kind == .read) return fileReply(request.id, reply.data);
            if (reply.status == .conflict) {
                assert(input.op == .put);
                input.op = .overwrite;
                _ = try files.locked(input, null);
            }
            return .{ .ok = reply.data };
        }

        fn fileReply(id: u32, data: []const u8) error{Limit}!python_vm.Reply {
            const capacity = 256 << 10;
            if (data.len > capacity) return error.Limit;
            if (!std.unicode.utf8ValidateSlice(data)) return .uncertain;
            // Rust and Wasm fit the entire escaped reply in one Python input frame.
            if (data.len > (capacity - 64) / 6) {
                var count = Io.Writer.Discarding.init(&.{});
                std.json.Stringify.value(.{
                    .id = id,
                    .status = "ok",
                    .data = data,
                }, .{}, &count.writer) catch unreachable;
                if (count.fullCount() > capacity) return error.Limit;
            }
            return .{ .ok = data };
        }
    };

    pub const JavaScript = struct {
        scoped: *const Scoped,
        session: Sessions,

        /// Run a fresh module without the session's providers or mutable globals.
        pub fn exec(self: *const JavaScript, options: Exec) (Admission || Io.Cancelable)!Receipt {
            return self.scoped.exec(options);
        }

        /// The caller owns the manual cell. The machine and grants must outlive it.
        pub fn spawn(self: *const JavaScript, options: Options) Error!Cell {
            return self.session.runtime.create(.{
                .all_tools = options.all_tools,
                .limits = options.limits,
                .stored = options.stored,
                .storage_bytes = options.storage_bytes,
                .sandbox = options.sandbox,
            }, .{ .source = options.source, .language = options.language });
        }

        /// Restore outstanding calls without dispatching them or retaining the bytes.
        pub fn restore(self: *const JavaScript, snapshot: []const u8) Error!Cell {
            return self.restoreScoped(snapshot, .{
                .read = &.{},
                .write = &.{},
                .env = &.{},
                .bytes = false,
                .exchange = false,
            });
        }

        /// Raw snapshots omit host policy. Rebind grants from the authenticated journal.
        pub fn restoreScoped(
            self: *const JavaScript,
            snapshot: []const u8,
            grants: Grants,
        ) Error!Cell {
            return self.session.runtime.thaw(snapshot, grants, false);
        }
    };

    /// A view cannot edit the grant or retrieve the owner's dispatch function.
    pub const Scoped = opaque {
        fn policy(self: *const Scoped) *const Policy {
            return @ptrCast(@alignCast(self));
        }

        /// The caller owns the receipt. Caller cancellation propagates through std.Io.
        pub fn exec(self: *const Scoped, options: Exec) (Admission || Io.Cancelable)!Receipt {
            const child = try self.policy().narrow(.{
                .programs = options.programs,
                .tools = options.tools,
                .limits = options.limits,
            });
            if (!contains(child.grants.languages, "js")) return error.Denied;
            const shared = child.shared;
            try shared.io.checkCancel();
            var scratch = Arena.init(shared.allocator);
            defer scratch.deinit();
            const tools = if (options.tools) |names|
                try copy(scratch.allocator(), names)
            else
                child.grants.host_tools;
            const raw = try backend.Cell.openIsolated(child.limits.memory_bytes, child.limits.fuel);
            var cell = try Cell.init(.{
                .allocator = shared.allocator,
                .shared = shared,
            }, raw, .{});
            defer cell.deinit();
            var run: Run = .{
                .shared = shared,
                .tools = tools,
                .network_id = options.network_id,
                .network_deadline = if (options.network_id != null) .fromNow(shared.io, .{
                    .clock = .boot,
                    .raw = .fromSeconds(10),
                }) else null,
                .net = @ptrCast(&child),
            };
            const result = run.execute(&cell, options.source) catch |err| switch (err) {
                error.Closed => return .{ .status = .cancelled, .arena = .init(shared.allocator) },
                error.ReportLimit => return .{
                    .status = .{ .limited = .output_bytes },
                    .arena = .init(shared.allocator),
                },
                else => return err,
            };
            const status: Outcome = run.status orelse switch (cell.raw.limit) {
                .fuel => .{ .limited = .fuel },
                .memory => .{ .limited = .memory_bytes },
                .none => if (result.status == .done) .{ .exited = 0 } else .{ .failed = .guest },
            };
            return .{
                .status = status,
                .output = if (status == .cancelled or
                    (status == .failed and status.failed == .permission_denied)) &.{} else result.output,
                .arena = result.arena,
            };
        }
    };

    // Link a wait only while its driver's wake address remains stable. Close takes the same lock.
    const Run = struct {
        shared: *Shared,
        session: ?*Session = null,
        tools: Names,
        network_id: ?[]const u8 = null,
        network_deadline: ?Io.Clock.Timestamp = null,
        first_fetch: ?u32 = null,
        net: ?*const Network = null,
        status: ?Outcome = null,
        node: std.DoublyLinkedList.Node = .{},
        wake: *Io.Event = undefined,

        fn execute(self: *Run, cell: *Cell, source: []const u8) (Error || Io.Cancelable)!Result {
            try cell.update(cell.raw.start("{\"ordered\":true,\"room\":0,\"stored\":[]}", source));
            return CellContext.drive(cell, self.shared.host, self);
        }

        fn attach(self: *Run, wake: *Io.Event) void {
            const shared = self.shared;
            shared.mutex.lockUncancelable(shared.io);
            defer shared.mutex.unlock(shared.io);
            self.wake = wake;
            shared.active.append(&self.node);
            assert(shared.active.last == &self.node);
            assert(self.node.next == null);
        }

        fn detach(self: *Run) void {
            const shared = self.shared;
            shared.mutex.lockUncancelable(shared.io);
            defer shared.mutex.unlock(shared.io);
            shared.active.remove(&self.node);
            assert(shared.active.last != &self.node);
            assert(shared.active.first != &self.node);
        }

        fn callback(self: *Run, call: Call) bool {
            if (self.shared.transport != null and std.mem.eql(u8, call.tool, "fetch")) return false;
            return contains(self.tools, call.tool);
        }

        fn fetch(self: *Run, call: Call) bool {
            const id = self.network_id orelse return false;
            return validId(id) and self.shared.transport != null and
                std.mem.eql(u8, call.tool, "fetch") and contains(self.tools, call.tool);
        }

        fn get(self: *Run, call: Call, owned: *?[]const u8) Io.Cancelable!Answer {
            if (self.first_fetch != call.id) return .{ .message = "limit" };
            var arena = Arena.init(self.shared.allocator);
            defer arena.deinit();
            const gpa = arena.allocator();
            if (call.input.len > 49154 or call.input.len == 0 or call.input[0] != '"')
                return .{ .message = "invalid" };
            const url = std.json.parseFromSliceLeaky([]const u8, gpa, call.input, .{}) catch
                return .{ .message = "invalid" };
            const id = std.json.Stringify.valueAlloc(gpa, .{ self.network_id.?, call.id }, .{}) catch
                return .{ .message = "limit" };
            const response = self.net.?.request(gpa, .{
                .id = id,
                .deadline = self.network_deadline,
                .input = .{ .http = .{
                    .method = "GET",
                    .url = url,
                    .body = "",
                    .headers = &.{},
                    .follow = true,
                } },
            }) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return .{ .message = @errorName(err) },
            };
            const r = response.reply;
            owned.* = self.shared.allocator.print("{{\"body\":{f},\"headers\":{f},\"protocol\":{f}," ++
                "\"reason\":{f},\"status\":{d},\"redirects\":{d},\"url\":{f}}}", .{
                std.json.fmt(r.body, .{ .emit_strings_as_arrays = true }),
                std.json.fmt(r.headers, .{}),
                std.json.fmt(r.protocol, .{}),
                std.json.fmt(r.reason, .{}),
                r.status,
                response.redirects,
                std.json.fmt(response.url, .{}),
            }) catch return .{ .message = "limit" };
            return .{ .value = owned.*.? };
        }

        fn admit(self: *Run, events: []const Event) bool {
            if (self.shared.closed.isSet()) {
                self.status = .cancelled;
                return false;
            }
            for (events) |event| {
                if (event != .call) continue;
                // Reserve the sole exchange in guest order, before any worker starts.
                if (self.first_fetch == null and self.fetch(event.call)) self.first_fetch = event.call.id;
                if (event.call.timer_ms != null or (!self.callback(event.call) and !self.fetch(event.call))) {
                    self.status = .{ .failed = .permission_denied };
                    return false;
                }
            }
            return true;
        }
    };
};
