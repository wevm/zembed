//! A manual cell: a run that stops at each of its host's calls. The library owns the cell. This
//! file keeps its last report and drives the runtime's own tools and timers between stops.
const std = @import("std");
const core = @import("core.zig");
const host = @import("host.zig");
const json = @import("json.zig");
const runs = @import("run.zig");
const zembed = @import("root.zig");
const c = core.c;
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const Io = std.Io;
const Error = zembed.Error;
const Call = zembed.Call;
const State = zembed.State;

/// The interpreter that a cell runs, by its name on the wire.
pub const Language = enum { js, sh, py };

/// A cell the caller steps and settles, and frees with `deinit`.
pub const Cell = struct {
    inner: *Inner,

    /// `now` moves a deterministic cell's clock before it reads the answer. Other cells ignore it.
    pub const Resolution = struct { id: u32, value: []const u8 = "null", now: ?f64 = null };
    pub const Rejection = struct { id: u32, message: []const u8, now: ?f64 = null };
    /// A journaled reply to a saved call. The first pass delivers these in slice order.
    pub const Delivery = union(enum) { resolve: Resolution, reject: Rejection };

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

    /// `auto` fires timers inside `next` and fails a cell that waits with nothing pending.
    /// `manual` leaves each timer in `pending` for the host and keeps such a cell waiting.
    pub const Timers = enum { auto, manual };
    pub const NextError = Error || Io.Cancelable || error{Unanswered};

    const Inner = struct {
        shared: *host.Shared,
        job: *c.zembed_job,
        driver: runs.Driver,
        /// The text of every pending call by the library's slot, null once settled.
        slots: std.ArrayList(?[]u8) = .empty,
        /// The pending calls in the order of their slots, from `first` on, and the slot of each.
        pending: std.ArrayList(Call) = .empty,
        numbers: std.ArrayList(u32) = .empty,
        first: usize = 0,
        /// Holds the text of `current`.
        report: Arena,
        current: State = .{ .status = .paused },
        /// The state the last `next` returned, which the driver keeps until the next one.
        pass: State = .{ .status = .paused },
        /// `current` misses a step.
        stale: bool = true,
        /// A report listed a call that waits for a backend's late answer. Few cells do.
        loads: bool = false,
        /// `next` failed halfway, which closes the cell.
        broken: bool = false,
        /// The result, in the driver's memory, once `next` returned null.
        done: ?[]const u8 = null,
        taken: bool = false,

        fn destroy(inner: *Inner) void {
            const gpa = inner.shared.gpa;
            if (!inner.broken) inner.driver.deinit();
            inner.clear();
            inner.slots.deinit(gpa);
            inner.pending.deinit(gpa);
            inner.numbers.deinit(gpa);
            inner.report.deinit();
            gpa.destroy(inner);
        }

        fn clear(inner: *Inner) void {
            for (inner.slots.items) |text| if (text) |bytes| inner.shared.gpa.free(bytes);
            inner.slots.clearRetainingCapacity();
            inner.pending.clearRetainingCapacity();
            inner.numbers.clearRetainingCapacity();
            inner.first = 0;
        }

        fn order(slot: u32, other: u32) std.math.Order {
            return std.math.order(slot, other);
        }

        // Drops the settled call of `slot`. The shorter side of the list moves, so answers in
        // order, forward or backward, move none.
        fn settle(inner: *Inner, slot: u32) Error!void {
            if (slot >= inner.slots.items.len) return error.Unsupported;
            const bytes = inner.slots.items[slot] orelse return;
            const at = inner.first + std.sort.lowerBound(u32, inner.numbers.items[inner.first..], slot, order);
            assert(inner.numbers.items[at] == slot);
            if (at - inner.first < inner.pending.items.len - at) {
                @memmove(inner.pending.items[inner.first + 1 .. at + 1], inner.pending.items[inner.first..at]);
                @memmove(inner.numbers.items[inner.first + 1 .. at + 1], inner.numbers.items[inner.first..at]);
                inner.first += 1;
            } else {
                _ = inner.pending.orderedRemove(at);
                _ = inner.numbers.orderedRemove(at);
            }
            inner.shared.gpa.free(bytes);
            inner.slots.items[slot] = null;
        }

        // Adds a call in the next slot, and first reclaims the front of a list that is half settled.
        fn add(inner: *Inner, call: Call) Allocator.Error!void {
            const gpa = inner.shared.gpa;
            if (inner.first > inner.pending.items.len / 2) {
                inner.pending.replaceRangeAssumeCapacity(0, inner.first, &.{});
                inner.numbers.replaceRangeAssumeCapacity(0, inner.first, &.{});
                inner.first = 0;
            }
            try inner.slots.ensureUnusedCapacity(gpa, 1);
            try inner.pending.ensureUnusedCapacity(gpa, 1);
            try inner.numbers.ensureUnusedCapacity(gpa, 1);
            const kept, const bytes = try keep(gpa, call);
            if (late(kept)) inner.loads = true;
            inner.numbers.appendAssumeCapacity(@intCast(inner.slots.items.len));
            inner.slots.appendAssumeCapacity(bytes);
            inner.pending.appendAssumeCapacity(kept);
        }

        // A failed pass can leave supplied calls half done, so the cell closes with it.
        fn fail(inner: *Inner) void {
            if (inner.broken) return;
            inner.driver.deinit();
            inner.broken = true;
        }

        // Reads what the last steps changed. A report lists only the calls made since the one
        // before, so a long run of calls stays cheap.
        fn refresh(inner: *Inner) Error!void {
            if (!inner.stale) return;
            const shared = inner.shared;
            var out: core.Buffer = .{};
            {
                const entered = shared.enter();
                defer shared.leave(entered);
                try core.checkCell(Error, c.zembed_job_delta(inner.job, &out.raw));
            }
            _ = inner.report.reset(.retain_capacity);
            const arena = inner.report.allocator();
            inner.current = .{ .status = inner.current.status };
            // A report without `removed` replaces every slot, as the next one after a failure does.
            const wire = try json.parse(Wire, arena, try out.take(arena));
            if (wire.removed) |removed| {
                for (removed) |slot| try inner.settle(slot);
            } else inner.clear();
            for (wire.pending) |item| try inner.add(item.call());
            inner.current = try wire.state(arena);
            inner.current.pending = inner.pending.items[inner.first..];
            inner.stale = false;
        }
    };

    // The call with its text in one allocation, which the caller frees.
    fn keep(gpa: Allocator, call: Call) Allocator.Error!struct { Call, []u8 } {
        const bytes = try gpa.alloc(u8, call.tool.len + call.input.len + call.operation_id.len);
        var kept = call;
        var at: usize = 0;
        inline for (.{ "tool", "input", "operation_id" }) |field| {
            const text = @field(call, field);
            @memcpy(bytes[at..][0..text.len], text);
            @field(kept, field) = bytes[at..][0..text.len];
            at += text.len;
        }
        assert(at == bytes.len);
        return .{ kept, bytes };
    }

    // A state as the library writes it.
    const Wire = struct {
        status: zembed.Status,
        removed: ?[]const u32 = null,
        pending: []const json.Item = &.{},
        events: []const json.Item = &.{},
        value: ?json.Raw = null,
        @"error": ?zembed.Failure = null,
        limit: ?runs.Limit = null,

        // The state without its pending calls.
        fn state(wire: Wire, arena: Allocator) Allocator.Error!State {
            return .{
                .status = wire.status,
                .events = try json.events(arena, wire.events),
                .@"error" = wire.@"error",
                .limit = if (wire.limit) |limit| runs.limitOf(limit) else null,
                .value = if (wire.value) |value| value.text else null,
            };
        }
    };

    /// Takes over `job`, whose memory a failure returns to the library.
    pub fn adopt(shared: *host.Shared, job: *c.zembed_job) Allocator.Error!Cell {
        errdefer runs.release(shared, job);
        const inner = try shared.gpa.create(Inner);
        inner.* = .{ .shared = shared, .job = job, .driver = undefined, .report = .init(shared.gpa) };
        inner.driver.init(shared, job);
        return .{ .inner = inner };
    }

    pub fn deinit(cell: *Cell) void {
        const shared = cell.inner.shared;
        const job = cell.inner.job;
        cell.inner.destroy();
        runs.release(shared, job);
        cell.* = undefined;
    }

    /// The cell owns these slices until the next read of its state, step or deinit. After a
    /// report error only deinit remains valid. Invalid JSON, unknown calls and wrong phases do
    /// not advance it. A report that memory refuses reads as a failure.
    pub fn state(cell: *const Cell) State {
        cell.inner.refresh() catch |err| return .{
            .status = .failed,
            .@"error" = .{ .message = @errorName(err) },
        };
        return cell.inner.current;
    }

    // Runs one call that advances the cell, whose next report the library then holds.
    fn step(cell: *Cell, comptime call: anytype, args: anytype) Error!void {
        const inner = cell.inner;
        if (inner.broken) return error.Closed;
        const entered = inner.shared.enter();
        defer inner.shared.leave(entered);
        inner.stale = true;
        return core.checkCell(Error, @call(.auto, call, .{inner.job} ++ args));
    }

    // Whether the call waits for a backend's late answer, which the library reads from its own
    // table when the cell asks for the file again.
    fn late(call: Call) bool {
        return std.mem.eql(u8, call.tool, "fs.load");
    }

    // Whether the call `id` is late. The host read its ID from one of these reports. A cell without
    // late calls skips the search, so 10,000 answers cost 10,000 steps.
    fn loads(cell: *Cell, id: u32) bool {
        if (!cell.inner.loads) return false;
        for ([_][]const Call{ cell.inner.pending.items[cell.inner.first..], cell.inner.pass.pending }) |reported| {
            for (reported) |call| if (call.id == id and late(call)) return true;
        }
        return false;
    }

    /// Settles one call with a JSON value. A timer needs only its id.
    pub fn resolve(cell: *Cell, answer: Resolution) Error!void {
        // The library reads an empty value as null.
        if (answer.value.len == 0) return error.InvalidJson;
        const now = answer.now orelse std.math.nan(f64);
        if (cell.loads(answer.id)) try cell.inner.shared.reload();
        return cell.step(c.zembed_job_resolve, .{ answer.id, core.str(answer.value), now });
    }

    /// Rejects one tool promise with a plain error message.
    pub fn reject(cell: *Cell, answer: Rejection) Error!void {
        const now = answer.now orelse std.math.nan(f64);
        return cell.step(c.zembed_job_reject, .{ answer.id, core.str(answer.message), now });
    }

    /// Continues a cell that its slice paused.
    pub fn proceed(cell: *Cell) Error!void {
        return cell.step(c.zembed_job_proceed, .{});
    }

    /// Moves out the answers settled since the last take, oldest first, including those `next`
    /// and a replay settled. Empty unless the cell is deterministic. Without memory for them the
    /// cell closes and the result is empty, so a journal never misses an answer in silence.
    pub fn takeAnswers(cell: *Cell) Answers {
        const inner = cell.inner;
        var arena: Arena = .init(inner.shared.gpa);
        const items = readAnswers(inner, arena.allocator()) catch {
            inner.fail();
            arena.deinit();
            return .{ .arena = .init(inner.shared.gpa), .items = &.{} };
        };
        return .{ .arena = arena, .items = items };
    }

    const WireAnswer = struct {
        call: struct {
            type: enum { tool, timer, clock },
            id: u32 = 0,
            name: []const u8 = "",
            input: ?json.Raw = null,
            omitted: bool = false,
            operationId: []const u8 = "",
            delayMs: ?json.Raw = null,
        },
        value: ?json.Raw = null,
        message: ?[]const u8 = null,
        now: ?f64 = null,
        sync: bool = false,
    };

    fn readAnswers(inner: *Inner, arena: Allocator) Error![]const Answered {
        var out: core.Buffer = .{};
        {
            const entered = inner.shared.enter();
            defer inner.shared.leave(entered);
            try core.checkCell(Error, c.zembed_job_answers(inner.job, &out.raw));
        }
        const wire = try json.parse([]const WireAnswer, arena, try out.take(arena));
        const items = try arena.alloc(Answered, wire.len);
        for (wire, items) |from, *to| to.* = switch (from.call.type) {
            .clock => .{ .clock = readings: {
                const pairs = try json.parse([]const struct { f64, u32 }, arena, from.value.?.text);
                const clock = try arena.alloc(Reading, pairs.len);
                for (pairs, clock) |pair, *reading| reading.* = .{ .ms = pair[0], .count = pair[1] };
                break :readings clock;
            } },
            .tool, .timer => .{
                .call = if (from.call.type == .timer) json.timer(from.call.id, from.call.delayMs) else .{
                    .id = from.call.id,
                    .tool = from.call.name,
                    .input = if (from.call.input) |input| input.text else "null",
                    .omitted = from.call.omitted,
                    .operation_id = from.call.operationId,
                },
                .value = if (from.value) |value| value.text else "null",
                .message = from.message,
                .now = from.now,
                .sync = from.sync,
            },
        };
        return items;
    }

    // Reads the bytes one call of the library writes.
    fn save(inner: *Inner, comptime call: anytype) Error!core.Buffer {
        if (inner.broken) return error.Closed;
        var out: core.Buffer = .{};
        const entered = inner.shared.enter();
        defer inner.shared.leave(entered);
        try core.checkCell(Error, call(inner.job, &out.raw));
        return out;
    }

    /// Writes only the raw snapshot of a cell that waits. The caller owns and flushes the writer.
    pub fn snapshot(cell: *Cell, writer: *Io.Writer) Io.Writer.Error!void {
        var out = save(cell.inner, c.zembed_job_snapshot) catch return error.WriteFailed;
        defer out.free();
        return writer.writeAll(out.bytes());
    }

    /// Copy the last clean wait, including the accumulated result and unread answers. The
    /// caller owns the bytes and frees them with the runtime allocator. Authenticate them
    /// with the run's identity before restore. The checksum detects damage, not substitution,
    /// and restore's checks refuse known forgeries without proving a forged heap sound.
    pub fn checkpoint(cell: *Cell) Error![]u8 {
        var out = try save(cell.inner, c.zembed_job_checkpoint);
        return out.take(cell.inner.shared.gpa);
    }

    /// Write the stable operation ID of the call `id` that `state` or `next` lists, or that a
    /// call event names. Writes nothing for a call without one.
    pub fn writeOperation(cell: *const Cell, w: *Io.Writer, id: u32) Io.Writer.Error!void {
        const now = cell.state();
        for ([_]State{ now, cell.inner.pass }) |report| {
            for (report.pending) |call| if (call.id == id) return w.writeAll(call.operation_id);
            for (report.events) |event| if (event == .call and event.call.id == id) return w.writeAll(event.call.operation_id);
        }
    }

    /// Run the runtime's tools and timers until every pending call is the host's, then return
    /// the state, or null once the cell ends. No supplied call runs between returns, so a
    /// snapshot after `next` holds none. The host settles at least one call before the next
    /// `next`, or it returns `error.Unanswered`. The events gather every report since the last
    /// return. The cell owns them until the next `next` or deinit.
    pub fn next(cell: *Cell) NextError!?State {
        const inner = cell.inner;
        if (inner.broken) return error.Closed;
        if (inner.done != null) return null;
        errdefer inner.fail();
        inner.pass = .{ .status = .paused };
        inner.stale = true;
        const text = switch (inner.driver.run(.{}) catch |err| return core.narrow(NextError, error.Storage, err)) {
            .done => |text| {
                inner.done = text;
                return null;
            },
            .idle => |text| text,
        };
        const arena = inner.driver.scratch.allocator();
        const wire = try json.parse(Wire, arena, text);
        inner.pass = try wire.state(arena);
        const pending = try arena.alloc(Call, wire.pending.len);
        for (wire.pending, pending) |item, *call| {
            call.* = item.call();
            if (late(call.*)) inner.loads = true;
        }
        inner.pass.pending = pending;
        return inner.pass;
    }

    /// The outcome once `next` returns null, as `exec` returns it. The caller owns the run.
    /// Call it once. Before the cell ends, or a second time, it returns `error.NotPaused`.
    pub fn result(cell: *Cell, diagnostics: ?*zembed.Diagnostics) zembed.ExecError!zembed.Run {
        const inner = cell.inner;
        if (inner.broken) return error.Closed;
        const text = inner.done orelse return error.NotPaused;
        if (inner.taken) return error.NotPaused;
        inner.taken = true;
        return runs.finish(inner.shared.gpa, text, diagnostics);
    }
};

/// Starts a manual JavaScript cell on the runtime behind `link`.
pub fn spawn(link: host.Link, source: []const u8, options: zembed.Options) Error!Cell {
    const shared = link.shared;
    // The previous cell goes on every path. The library consumes its job once it has the call.
    var spare = options.previous;
    defer if (spare) |old| old.deinit();
    var text: Io.Writer.Allocating = .init(shared.gpa);
    defer text.deinit();
    try writeSpawn(shared.gpa, &text.writer, options);
    const raw = try link.acquire();
    defer link.release();
    const previous = if (spare) |old| lent: {
        const job = old.inner.job;
        old.inner.destroy();
        old.* = undefined;
        spare = null;
        break :lent job;
    } else null;
    var job: ?*c.zembed_job = null;
    const status = status: {
        const entered = shared.enter();
        defer shared.leave(entered);
        break :status c.zembed_runtime_spawn_reusing(raw, core.str(source), core.str(text.written()), previous, &job);
    };
    try core.checkCell(Error, status);
    return .adopt(shared, job.?);
}

fn writeSpawn(gpa: Allocator, out: *Io.Writer, options: zembed.Options) Error!void {
    try json.valid(gpa, options.all_tools);
    try json.context(gpa, options.context);
    try json.distinct(options.bytes);
    for (options.answers) |answer| try validAnswer(gpa, answer);
    var object = json.Object.begin(out) catch return error.OutOfMemory;
    json.stored(gpa, &object, options.stored) catch |err| return switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => |other| other,
    };
    writeFields(&object, options) catch return error.OutOfMemory;
}

fn writeFields(object: *json.Object, options: zembed.Options) Io.Writer.Error!void {
    try object.raw("allTools", options.all_tools);
    try object.raw("context", options.context);
    try json.bytes(object, options.bytes);
    try writeDeterministic(object, options.deterministic);
    try object.field("typescript", options.typescript);
    try json.cellLimits(object, options.limits);
    try object.field("storageBytes", options.storage_bytes);
    if (options.timers != .auto) try object.field("timers", options.timers);
    try writeAnswers(object, options.answers);
    try object.field("id", options.id);
    try object.end();
}

fn writeDeterministic(object: *json.Object, seed: ?zembed.Deterministic) Io.Writer.Error!void {
    const d = seed orelse return;
    try object.field("deterministic", .{ .seed = d.seed, .startedAt = d.started_at });
}

fn validAnswer(gpa: Allocator, answer: Cell.Answered) Error!void {
    if (answer.clock.len != 0) return;
    try json.valid(gpa, answer.call.input);
    try json.valid(gpa, answer.value);
}

fn writeAnswers(object: *json.Object, answers: []const Cell.Answered) Io.Writer.Error!void {
    if (answers.len == 0) return;
    const out = object.out;
    try object.name("answers");
    try out.writeByte('[');
    for (answers, 0..) |answer, i| {
        if (i != 0) try out.writeByte(',');
        var fields = try json.Object.begin(out);
        try fields.name("call");
        var call = try json.Object.begin(out);
        if (answer.clock.len != 0) {
            try call.field("type", "clock");
            try call.end();
            try fields.name("value");
            try out.writeByte('[');
            for (answer.clock, 0..) |reading, at| {
                if (at != 0) try out.writeByte(',');
                try std.json.Stringify.value(.{ reading.ms, reading.count }, .{}, out);
            }
            try out.writeByte(']');
            try fields.end();
            continue;
        }
        if (answer.call.timer_ms) |delay| {
            try call.field("type", "timer");
            try call.field("id", answer.call.id);
            try call.field("delayMs", delay);
        } else {
            try call.field("type", "tool");
            try call.field("id", answer.call.id);
            try call.field("name", answer.call.tool);
            try call.raw("input", answer.call.input);
            if (answer.call.omitted) try call.field("omitted", true);
        }
        try call.end();
        if (answer.message) |message| try fields.field("message", message) else try fields.raw("value", answer.value);
        try fields.field("now", answer.now);
        if (answer.sync) try fields.field("sync", true);
        try fields.end();
    }
    try out.writeByte(']');
}

/// Starts a manual shell or Python cell.
pub fn spawnScript(link: host.Link, language: Language, source: []const u8, options: zembed.ScriptOptions) Error!Cell {
    const shared = link.shared;
    for (options.answers) |answer| try validAnswer(shared.gpa, answer);
    var text: Io.Writer.Allocating = .init(shared.gpa);
    defer text.deinit();
    writeScript(&text.writer, language, options) catch return error.OutOfMemory;
    const raw = try link.acquire();
    defer link.release();
    var job: ?*c.zembed_job = null;
    const status = status: {
        const entered = shared.enter();
        defer shared.leave(entered);
        break :status c.zembed_runtime_spawn(raw, core.str(source), core.str(text.written()), &job);
    };
    try core.checkCell(Error, status);
    return .adopt(shared, job.?);
}

fn writeScript(out: *Io.Writer, language: Language, options: zembed.ScriptOptions) Io.Writer.Error!void {
    var object = try json.Object.begin(out);
    try object.field("language", language);
    try object.field("stdin", options.stdin);
    try object.field("argv", options.argv);
    try object.field("hostCommands", options.host_commands);
    try writeDeterministic(&object, options.deterministic);
    try writeAnswers(&object, options.answers);
    try object.field("id", options.id);
    try object.end();
}

/// Restores a raw snapshot.
pub fn restore(link: host.Link, bytes: []const u8, limits: zembed.Limits) Error!Cell {
    const shared = link.shared;
    const text = try restoreOptions(shared, limits);
    defer shared.gpa.free(text);
    const raw = try link.acquire();
    defer link.release();
    var job: ?*c.zembed_job = null;
    const status = status: {
        const entered = shared.enter();
        defer shared.leave(entered);
        break :status c.zembed_runtime_restore(raw, core.str(bytes), core.str(text), &job);
    };
    try core.checkCell(Error, status);
    return .adopt(shared, job.?);
}

/// The options of a restore, whose heap falls back to the tool's own.
pub fn restoreOptions(shared: *host.Shared, limits: zembed.Limits) Allocator.Error![]u8 {
    var chosen = limits;
    chosen.memory_bytes = limits.memory_bytes orelse shared.restore_memory_bytes;
    var text: Io.Writer.Allocating = .init(shared.gpa);
    defer text.deinit();
    writeRestore(&text.writer, chosen) catch return error.OutOfMemory;
    return text.toOwnedSlice();
}

fn writeRestore(out: *Io.Writer, limits: zembed.Limits) Io.Writer.Error!void {
    var object = try json.Object.begin(out);
    try json.cellLimits(&object, limits);
    try object.end();
}

/// Restores a checkpoint, which `replies` then answers in order.
pub fn restoreCheckpoint(link: host.Link, language: Language, bytes: []const u8, replies: []const Cell.Delivery) Error!Cell {
    const shared = link.shared;
    var text: Io.Writer.Allocating = .init(shared.gpa);
    defer text.deinit();
    for (replies) |reply| if (reply == .resolve) try json.valid(shared.gpa, reply.resolve.value);
    writeReplies(&text.writer, replies) catch return error.OutOfMemory;
    const raw = try link.acquire();
    defer link.release();
    var job: ?*c.zembed_job = null;
    const status = status: {
        const entered = shared.enter();
        defer shared.leave(entered);
        break :status c.zembed_runtime_restore_checkpoint(
            raw,
            core.str(@tagName(language)),
            core.str(bytes),
            core.str(text.written()),
            &job,
        );
    };
    try core.checkCell(Error, status);
    return .adopt(shared, job.?);
}

fn writeReplies(out: *Io.Writer, replies: []const Cell.Delivery) Io.Writer.Error!void {
    try out.writeByte('[');
    for (replies, 0..) |reply, i| {
        if (i != 0) try out.writeByte(',');
        var fields = try json.Object.begin(out);
        switch (reply) {
            .resolve => |item| {
                try fields.field("id", item.id);
                try fields.raw("value", item.value);
                try fields.field("now", item.now);
            },
            .reject => |item| {
                try fields.field("id", item.id);
                try fields.field("message", item.message);
                try fields.field("now", item.now);
            },
        }
        try fields.end();
    }
    try out.writeByte(']');
}
