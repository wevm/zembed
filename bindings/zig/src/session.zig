//! Sessions: one realm across many turns. The library owns the realm. This file keeps the
//! listeners, and the host each turn dispatches to.
const std = @import("std");
const core = @import("core.zig");
const cells = @import("cell.zig");
const host = @import("host.zig");
const json = @import("json.zig");
const runs = @import("run.zig");
const zembed = @import("root.zig");
const c = core.c;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Cell = zembed.Cell;
const Error = zembed.Error;
const Event = zembed.Event;
const ExecError = zembed.ExecError;
const Host = zembed.Host;

/// Creates and restores sessions on the runtime that owns it.
pub const Sessions = struct {
    shared: *host.Shared,

    /// The caller owns the session. The runtime must outlive it.
    pub fn create(self: Sessions, options: zembed.SessionOptions) Error!Session {
        const shared = self.shared;
        const hook = try narrowed(shared.hook, options.host);
        try json.valid(shared.gpa, options.all_tools);
        try json.context(shared.gpa, options.context);
        try json.distinct(options.bytes);
        var text: Io.Writer.Allocating = .init(shared.gpa);
        defer text.deinit();
        var object = json.Object.begin(&text.writer) catch return error.OutOfMemory;
        json.stored(shared.gpa, &object, options.stored) catch |err| return switch (err) {
            error.WriteFailed => error.OutOfMemory,
            else => |other| other,
        };
        write(&object, options) catch return error.OutOfMemory;
        var raw: ?*c.zembed_session = null;
        const status = status: {
            const entered = shared.enter();
            defer shared.leave(entered);
            break :status c.zembed_session_create(shared.raw, core.str(text.written()), &raw);
        };
        try core.checkCell(Error, status);
        return Session.adopt(shared, raw.?, hook);
    }

    fn write(object: *json.Object, options: zembed.SessionOptions) Io.Writer.Error!void {
        try object.raw("allTools", options.all_tools);
        try object.raw("context", options.context);
        try json.bytes(object, options.bytes);
        try json.cellLimits(object, options.limits);
        try object.field("storageBytes", options.storage_bytes);
        try object.end();
    }

    /// Restore under the same or tighter runtime policy. The session copies the snapshot.
    /// The snapshot carries no authority: the restoring runtime's view supplies it.
    /// Use `current` to settle outstanding calls without dispatching them again.
    pub fn restore(self: Sessions, snapshot: []const u8) Error!Session {
        return self.restoreWith(snapshot, .{});
    }

    /// Restore with a heap size and tighter budgets within the runtime's ceilings.
    pub fn restoreWith(self: Sessions, snapshot: []const u8, limits: zembed.Limits) Error!Session {
        const shared = self.shared;
        const text = try cells.restoreOptions(shared, limits);
        defer shared.gpa.free(text);
        var raw: ?*c.zembed_session = null;
        const status = status: {
            const entered = shared.enter();
            defer shared.leave(entered);
            break :status c.zembed_session_restore(shared.raw, core.str(snapshot), core.str(text), &raw);
        };
        try core.checkCell(Error, status);
        var session = try Session.adopt(shared, raw.?, shared.hook);
        errdefer session.deinit();
        var job: ?*c.zembed_job = null;
        const claimed = claimed: {
            const entered = shared.enter();
            defer shared.leave(entered);
            break :claimed c.zembed_session_current(session.inner.raw, &job);
        };
        if (claimed == c.ZEMBED_STATUS_NOT_PAUSED) return session;
        try core.checkCell(Error, claimed);
        session.inner.turn = try .adopt(shared, job.?);
        return session;
    }
};

/// The host a narrower request leaves. An event hook of its own would see what the wider host
/// refused.
fn narrowed(allowed: Host, request: ?Host) Error!Host {
    const asked = request orelse return allowed;
    if (asked.actions and !allowed.actions) return error.CapabilityDenied;
    if (asked.on_event) |hook| {
        if (allowed.on_event == null or hook != allowed.on_event.?) return error.CapabilityDenied;
        if (asked.context != allowed.context) return error.CapabilityDenied;
    }
    return asked;
}

/// A session owns one realm. A turn borrows it until the session's deinit.
pub const Session = struct {
    inner: *Inner,

    const Listener = struct {
        id: u64,
        kind: zembed.EventKind,
        context: ?*anyopaque,
        notify: *const fn (?*anyopaque, Event) void,
    };

    const Inner = struct {
        shared: *host.Shared,
        raw: *c.zembed_session,
        hook: Host,
        /// The last manual turn, kept until the next one.
        turn: ?Cell = null,
        generation: u64 = 0,
        unavailable: bool = false,
        listeners: std.ArrayList(Listener) = .empty,
        next_id: u64 = 0,
        cursor: usize = 0,
        /// The host of the turn that runs now.
        active: Host = .{},

        fn emit(inner: *Inner, event: Event) void {
            // A listener may remove itself or append a listener for the next event.
            const end = inner.next_id;
            const kind = event.kind();
            inner.cursor = 0;
            while (inner.cursor < inner.listeners.items.len) {
                const listener = inner.listeners.items[inner.cursor];
                if (listener.id >= end) break;
                inner.cursor += 1;
                if (listener.kind != .all and listener.kind != kind) continue;
                listener.notify(listener.context, event);
            }
        }

        fn deliver(context: ?*anyopaque, event: Event) Io.Cancelable!void {
            const inner: *Inner = @ptrCast(@alignCast(context.?));
            inner.emit(event);
            if (inner.active.on_event) |hook| try hook(inner.active.context, event);
        }

        // Ends the last turn, and refuses the call while one still waits.
        fn idle(inner: *Inner) Error!void {
            if (inner.shared.closed.load(.acquire)) return error.Closed;
            if (inner.unavailable) return error.SessionUnavailable;
            if (inner.turn) |*turn| {
                if (waits(turn)) return error.SessionUnavailable;
                turn.deinit();
                inner.turn = null;
            }
        }

        // The library names a session that a turn holds or left `Busy` or `Closed`.
        fn check(status: i32) ExecError!void {
            return switch (status) {
                c.ZEMBED_STATUS_BUSY => error.SessionUnavailable,
                else => core.checkCell(ExecError, status),
            };
        }
    };

    fn waits(turn: *const Cell) bool {
        return switch (turn.state().status) {
            .waiting, .paused => true,
            .ok, .failed, .limited => false,
        };
    }

    fn adopt(shared: *host.Shared, raw: *c.zembed_session, hook: Host) Allocator.Error!Session {
        errdefer c.zembed_session_release(raw);
        const inner = try shared.gpa.create(Inner);
        inner.* = .{ .shared = shared, .raw = raw, .hook = hook };
        return .{ .inner = inner };
    }

    /// Observe exec events in registration order before the host hook and tools.
    /// Borrow context until off or deinit. Event slices last only for the call.
    pub fn on(
        self: *Session,
        kind: zembed.EventKind,
        context: ?*anyopaque,
        notify: *const fn (?*anyopaque, Event) void,
    ) Error!u64 {
        const inner = self.inner;
        if (inner.shared.closed.load(.acquire)) return error.Closed;
        const id = inner.next_id;
        try inner.listeners.append(inner.shared.gpa, .{ .id = id, .kind = kind, .context = context, .notify = notify });
        inner.next_id += 1;
        return id;
    }

    /// Remove one registration on this session, even during delivery. Ignore stale ids.
    pub fn off(self: *Session, id: u64) void {
        const inner = self.inner;
        for (inner.listeners.items, 0..) |listener, i| {
            if (listener.id != id) continue;
            _ = inner.listeners.orderedRemove(i);
            if (i < inner.cursor) inner.cursor -= 1;
            return;
        }
    }

    pub fn deinit(self: *Session) void {
        const inner = self.inner;
        const shared = inner.shared;
        inner.listeners.deinit(shared.gpa);
        if (inner.turn) |*turn| turn.deinit();
        const entered = shared.enter();
        c.zembed_session_release(inner.raw);
        shared.leave(entered);
        shared.gpa.destroy(inner);
        self.* = undefined;
    }

    /// Drive one turn. The caller owns the run, including only this turn's writes.
    /// A stopped turn returns `Failed`, `Denied`, `Limited` or `Canceled` and fills
    /// `options.diagnostics`. A thrown exception leaves the session usable.
    pub fn exec(self: *Session, source: []const u8, options: zembed.TurnOptions) ExecError!zembed.Run {
        const inner = self.inner;
        const shared = inner.shared;
        try shared.io.checkCancel();
        const hook = try narrowed(inner.hook, options.host);
        try inner.idle();
        // Without actions a turn reaches only the language itself.
        var turn = options;
        const wants_js = if (options.tools) |names| for (names) |name| {
            if (std.mem.eql(u8, name, "js")) break true;
        } else false else true;
        if (!hook.actions and wants_js) turn.tools = &.{"js"};
        const job = try self.start(c.zembed_session_exec, source, turn);
        defer runs.release(shared, job);
        inner.generation += 1;
        inner.active = hook;
        return runs.conclude(shared, job, .{ .context = inner, .deliver = Inner.deliver }, options.diagnostics);
    }

    /// The turn borrows the session until the next turn or session deinit.
    pub fn spawn(self: *Session, source: []const u8, options: zembed.TurnOptions) Error!Turn {
        const inner = self.inner;
        _ = try narrowed(inner.hook, options.host);
        try inner.idle();
        const job = self.start(c.zembed_session_spawn, source, options) catch |err|
            return core.narrow(Error, error.Unsupported, err);
        inner.generation += 1;
        inner.turn = try .adopt(inner.shared, job);
        return .{ .session = self.*, .generation = inner.generation };
    }

    fn start(self: *Session, comptime call: anytype, source: []const u8, options: zembed.TurnOptions) ExecError!*c.zembed_job {
        const shared = self.inner.shared;
        var text: Io.Writer.Allocating = .init(shared.gpa);
        defer text.deinit();
        writeTurn(&text.writer, options) catch return error.OutOfMemory;
        var job: ?*c.zembed_job = null;
        const entered = shared.enter();
        defer shared.leave(entered);
        try Inner.check(call(self.inner.raw, core.str(source), core.str(text.written()), &job));
        return job.?;
    }

    fn writeTurn(out: *Io.Writer, options: zembed.TurnOptions) Io.Writer.Error!void {
        var object = try json.Object.begin(out);
        try object.field("typescript", options.typescript);
        try object.field("tools", options.tools);
        const limits = options.limits;
        try json.cellLimits(&object, .{ .max_checks = limits.max_checks, .slice = limits.slice });
        try object.end();
    }

    /// Return the manual turn at a pause or wait, including after restore.
    pub fn current(self: *Session) ?Turn {
        const inner = self.inner;
        if (inner.unavailable) return null;
        const turn = if (inner.turn) |*turn| turn else return null;
        if (!waits(turn)) return null;
        return .{ .session = self.*, .generation = inner.generation };
    }

    /// Write an idle session or an active manual turn. The caller flushes the writer.
    pub fn snapshot(self: *Session, writer: *Io.Writer) Io.Writer.Error!void {
        const inner = self.inner;
        if (inner.unavailable) return error.WriteFailed;
        var out: core.Buffer = .{};
        defer out.free();
        const entered = inner.shared.enter();
        const status = c.zembed_session_snapshot(inner.raw, &out.raw);
        inner.shared.leave(entered);
        if (status != c.ZEMBED_STATUS_OK) return error.WriteFailed;
        return writer.writeAll(out.bytes());
    }
};

/// A manual turn borrows the session's cell. An old handle cannot advance another turn.
pub const Turn = struct {
    session: Session,
    generation: u64,

    /// Abandoning an active turn invalidates the session, not any earlier snapshot.
    pub fn deinit(self: *Turn) void {
        const inner = self.session.inner;
        if (self.generation == inner.generation and self.session.current() != null) inner.unavailable = true;
        self.* = undefined;
    }

    // The session's cell while this turn is current.
    fn cell(self: Turn) Error!*Cell {
        const inner = self.session.inner;
        if (self.generation != inner.generation or inner.unavailable) return error.SessionUnavailable;
        return if (inner.turn) |*turn| turn else error.SessionUnavailable;
    }

    /// The session owns the slices until the next step, turn or session deinit.
    pub fn state(self: Turn) zembed.State {
        const active = self.cell() catch return .{
            .status = .failed,
            .@"error" = .{ .message = "Session unavailable." },
        };
        return active.state();
    }

    /// Run the session's tools and timers until only the host's calls remain, as `Cell.next`.
    pub fn next(self: Turn) Cell.NextError!?zembed.State {
        const active = try self.cell();
        return active.next();
    }

    /// The turn's outcome once `next` returns null, as `Cell.result`.
    pub fn result(self: Turn, diagnostics: ?*zembed.Diagnostics) ExecError!zembed.Run {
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

    // A refused answer leaves the turn as it was. Any other failure stops it halfway.
    fn failure(self: Turn, err: Error) Error {
        switch (err) {
            error.InvalidJson, error.UnknownCall, error.NotPaused => {},
            else => self.session.inner.unavailable = true,
        }
        return err;
    }

    /// Write this turn's checkpoint. The caller flushes the writer.
    pub fn snapshot(self: Turn, writer: *Io.Writer) Io.Writer.Error!void {
        const active = self.cell() catch return error.WriteFailed;
        return active.snapshot(writer);
    }
};
