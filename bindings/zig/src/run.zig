//! Fresh runs and the loop that drives any job of the library: the library runs what it can,
//! and each action, request and timer it reports runs here on `Io` until its reply settles.
const std = @import("std");
const core = @import("core.zig");
const json = @import("json.zig");
const host = @import("host.zig");
const zembed = @import("root.zig");
const c = core.c;
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const Io = std.Io;
const Runtime = zembed.Runtime;
const Output = zembed.Output;
const Log = zembed.Log;
const Stored = zembed.Stored;
const ExecError = zembed.ExecError;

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
    failure: ?zembed.Failure = null,
    /// Set for `error.Denied`: the ungranted call, such as `fs.readText` or `js.exec`.
    tool: ?[]const u8 = null,
    /// Set for `error.Limited`.
    limit: ?zembed.Limit = null,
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
};

/// The library's names of the bounds, in a state or a result.
pub const Limit = enum { fuel, memoryBytes, operations, outputBytes };

pub fn limitOf(limit: Limit) zembed.Limit {
    return switch (limit) {
        .fuel => .fuel,
        .memoryBytes => .memory_bytes,
        .operations => .operations,
        .outputBytes => .output_bytes,
    };
}

const Outcome = struct {
    status: enum { ok, failed, denied, limited, cancelled },
    @"error": ?zembed.Failure = null,
    tool: []const u8 = "",
    limit: ?Limit = null,
    output: []const json.Item = &.{},
    logs: []const Log = &.{},
    stored: json.Entries = .{},
    value: ?json.Raw = null,

    fn outputs(self: Outcome, arena: Allocator) Allocator.Error![]const Output {
        const list = try arena.alloc(Output, self.output.len);
        for (self.output, list) |item, *entry| entry.* = item.output();
        return list;
    }
};

/// Splits the library's result into a run or its stop, whose details `diagnostics` receives.
pub fn finish(gpa: Allocator, text: []const u8, diagnostics: ?*Diagnostics) ExecError!Run {
    var arena: Arena = .init(gpa);
    errdefer arena.deinit();
    const outcome = try json.parse(Outcome, arena.allocator(), try arena.allocator().dupe(u8, text));
    if (outcome.status == .ok) return .{
        .output = try outcome.outputs(arena.allocator()),
        .logs = outcome.logs,
        .stored = outcome.stored.items,
        .value = if (outcome.value) |value| value.text else null,
        .arena = arena,
    };
    if (diagnostics) |diag| try explain(diag, text);
    return switch (outcome.status) {
        .ok => unreachable,
        .failed => error.Failed,
        .denied => error.Denied,
        .limited => error.Limited,
        .cancelled => error.Canceled,
    };
}

// Reads the stop into the diagnostics' own arena, so the details outlive the run.
fn explain(diag: *Diagnostics, text: []const u8) ExecError!void {
    _ = diag.arena.reset(.retain_capacity);
    diag.* = .{ .arena = diag.arena };
    const arena = diag.arena.allocator();
    const outcome = try json.parse(Outcome, arena, try arena.dupe(u8, text));
    assert(outcome.status != .ok);
    if (outcome.status == .cancelled) return;
    diag.output = try outcome.outputs(arena);
    diag.logs = outcome.logs;
    diag.stored = outcome.stored.items;
    diag.failure = outcome.@"error";
    diag.tool = if (outcome.status == .denied) outcome.tool else null;
    diag.limit = if (outcome.limit) |limit| limitOf(limit) else null;
}

/// Receives a step's events in order, before the step's work starts.
pub const Sink = struct {
    context: ?*anyopaque = null,
    deliver: ?*const fn (?*anyopaque, zembed.Event) Io.Cancelable!void = null,
};

/// What a drive returns besides its stop.
pub const Error = Runtime.Admission || Io.Cancelable || error{Unanswered};

/// Where a drive stopped. The slices live until the next step.
pub const Stop = union(enum) {
    /// The job ended with this result, as JSON.
    done: []const u8,
    /// Only the host's own calls remain, in this state, as JSON.
    idle: []const u8,
};

const Work = struct {
    token: u64,
    type: enum { tool, fetch, timer, load },
    delayMs: u32 = 0,
    url: []const u8 = "",
    id: u32 = 0,
    name: []const u8 = "",
    input: json.Raw = .{ .text = "null" },
    omitted: bool = false,
    operationId: []const u8 = "",
    view: usize = 0,
};

const Step = struct {
    progress: enum { done, waiting, idle, slice },
    events: []const json.Item = &.{},
    work: []const Work = &.{},
    state: ?json.Raw = null,
    result: ?json.Raw = null,
};

/// Steps one job and runs its work. Keep its address stable from `init` to `deinit`.
pub const Driver = struct {
    shared: *host.Shared,
    job: *c.zembed_job,
    waiter: host.Waiter = .{},
    workers: Io.Group = .init,
    answers: Io.Queue(*Flight),
    buffer: []*Flight = &.{},
    timers: std.ArrayList(Timer) = .empty,
    /// Holds the last step, which borrows `reply`.
    scratch: Arena,
    reply: core.Buffer = .{},
    /// The runtime's generation at the last step.
    seen: u64 = 0,

    const Timer = struct { token: u64, load: bool, deadline: Io.Clock.Timestamp };
    const fired = "{\"fired\":true}";
    const failed = "{\"failed\":true}";

    // One action or request on its worker, with everything it borrows.
    const Flight = struct {
        arena: Arena,
        token: u64,
        action: Runtime.Action = undefined,
        invocation: zembed.Invocation = undefined,
        url: []const u8 = "",
        reply: Io.Cancelable![]const u8 = failed,
    };

    /// Borrows `job`, which the caller releases after `deinit`.
    pub fn init(driver: *Driver, shared: *host.Shared, job: *c.zembed_job) void {
        driver.* = .{ .shared = shared, .job = job, .answers = .init(&.{}), .scratch = .init(shared.gpa) };
        shared.attach(&driver.waiter);
    }

    /// Cancels the work still out and waits for it.
    pub fn deinit(driver: *Driver) void {
        const gpa = driver.shared.gpa;
        const io = driver.shared.io;
        driver.workers.cancel(io);
        var ready: [1]*Flight = undefined;
        while ((driver.answers.getUncancelable(io, &ready, 0) catch unreachable) != 0) driver.end(ready[0]);
        gpa.free(driver.buffer);
        driver.timers.deinit(gpa);
        driver.scratch.deinit();
        driver.reply.free();
        driver.shared.detach(&driver.waiter);
        driver.* = undefined;
    }

    /// Steps the job until it ends or only the host's own calls remain.
    pub fn run(driver: *Driver, sink: Sink) Error!Stop {
        while (true) {
            try driver.shared.io.checkCancel();
            driver.seen = driver.shared.generation.load(.acquire);
            const step = try driver.next();
            if (sink.deliver) |deliver| for (step.events) |item| try deliver(sink.context, item.event());
            try driver.launch(step.work);
            switch (step.progress) {
                .done => return .{ .done = (step.result orelse return error.Unsupported).text },
                .slice => {},
                .idle, .waiting => {
                    if (step.state) |state| return .{ .idle = state.text };
                    try driver.wait();
                },
            }
        }
    }

    /// Answers an invoke job. Its handler runs here, so its answer keeps the provider's bytes.
    fn answer(driver: *Driver, options: Runtime.Invoke) Error!zembed.Answer {
        const shared = driver.shared;
        const first = try driver.next();
        if (first.progress == .done) {
            // A synchronous action answered inside the call that made the job.
            const result = (first.result orelse return error.Unsupported).text;
            const Wire = struct { value: ?json.Raw = null, message: ?json.Raw = null };
            const wire = try json.parse(Wire, driver.scratch.allocator(), result);
            return if (wire.message != null) .{ .message = shared.reply.items } else .{ .value = shared.reply.items };
        }
        if (first.work.len != 1) return error.Unsupported;
        const flight = try driver.board(first.work[0]);
        defer driver.end(flight);
        // An answer that is the input outlives the flight, so it borrows the caller's own bytes.
        flight.invocation.name = options.name;
        flight.invocation.input = options.input orelse "null";
        const reply = flight.action.run(flight.action.context, shared.io, flight.invocation);
        shared.retire(flight.invocation.runtime.fs.view);
        const given = try reply;
        try driver.settle(flight.token, written(flight.arena.allocator(), given));
        if ((try driver.next()).progress != .done) return error.Unsupported;
        return given;
    }

    fn next(driver: *Driver) Error!Step {
        _ = driver.scratch.reset(.retain_capacity);
        driver.reply.free();
        {
            const entered = driver.shared.enter();
            defer driver.shared.leave(entered);
            try core.checkCell(Error, c.zembed_job_step(driver.job, &driver.reply.raw));
        }
        return json.parse(Step, driver.scratch.allocator(), driver.reply.bytes());
    }

    // Starts each work item once. Inline fallback could block the control thread on its own
    // cancellation, so workers must run concurrently.
    fn launch(driver: *Driver, work: []const Work) Error!void {
        const shared = driver.shared;
        if (driver.buffer.len == 0 and work.len != 0) {
            // A worker can hold the buffer, so it never moves.
            driver.buffer = try shared.gpa.alloc(*Flight, c.ZEMBED_MAX_PENDING);
            driver.answers = .init(driver.buffer);
        }
        // Each reported view is this host's to release, even when the launch stops halfway.
        var started: usize = 0;
        errdefer for (work[started..]) |item| {
            if (item.view != 0) c.zembed_runtime_release(@ptrFromInt(item.view));
        };
        for (work) |item| {
            const delay: u32 = if (item.type == .timer) item.delayMs else 0;
            switch (item.type) {
                .timer, .load => try driver.timers.append(shared.gpa, .{
                    .token = item.token,
                    .load = item.type == .load,
                    .deadline = .fromNow(shared.io, .{ .clock = .awake, .raw = .fromMilliseconds(delay) }),
                }),
                .tool, .fetch => {
                    started += 1;
                    const flight = try driver.board(item);
                    errdefer {
                        if (item.type == .tool) shared.retire(flight.invocation.runtime.fs.view);
                        driver.end(flight);
                    }
                    const spawned = if (item.type == .tool)
                        driver.workers.concurrent(shared.io, runTool, .{ driver, flight })
                    else
                        driver.workers.concurrent(shared.io, runFetch, .{ driver, flight });
                    spawned catch return error.Limit;
                    continue;
                },
            }
            started += 1;
        }
    }

    // Copies one work item out of the step's reply.
    fn board(driver: *Driver, item: Work) Error!*Flight {
        const shared = driver.shared;
        // The slot releases the view from here on, whatever fails below.
        const link: ?host.Link = if (item.view != 0) try shared.adopt(@ptrFromInt(item.view), 0) else null;
        errdefer if (link) |view| shared.retire(view);
        const flight = try shared.gpa.create(Flight);
        errdefer shared.gpa.destroy(flight);
        flight.* = .{ .arena = .init(shared.gpa), .token = item.token };
        errdefer flight.arena.deinit();
        const arena = flight.arena.allocator();
        if (item.type == .fetch) {
            flight.url = try arena.dupe(u8, item.url);
            return flight;
        }
        flight.action = shared.actions.get(item.name) orelse return error.Unsupported;
        const name = try arena.dupe(u8, item.name);
        const input = try arena.dupe(u8, item.input.text);
        const operation = try arena.dupe(u8, item.operationId);
        const capabilities = try Runtime.capabilitiesOf(@ptrFromInt(item.view), arena);
        flight.invocation = .{
            .runtime = .of(link.?, capabilities),
            .id = item.id,
            .name = name,
            .input = input,
            .omitted = item.omitted,
            .operation_id = operation,
            .allocator = shared.gpa,
        };
        return flight;
    }

    fn end(driver: *Driver, flight: *Flight) void {
        flight.arena.deinit();
        driver.shared.gpa.destroy(flight);
    }

    fn runTool(driver: *Driver, flight: *Flight) Io.Cancelable!void {
        const action = flight.action;
        const outcome = action.run(action.context, driver.shared.io, flight.invocation);
        driver.shared.retire(flight.invocation.runtime.fs.view);
        flight.reply = if (outcome) |reply| written(flight.arena.allocator(), reply) else |err| err;
        driver.publish(flight);
    }

    fn runFetch(driver: *Driver, flight: *Flight) Io.Cancelable!void {
        const network = driver.shared.network.?;
        const arena = flight.arena.allocator();
        const reply = network.send(network.context, driver.shared.io, .{ .url = flight.url, .allocator = arena });
        flight.reply = if (reply) |landed| fetched(arena, landed) else |err| err;
        driver.publish(flight);
    }

    fn publish(driver: *Driver, flight: *Flight) void {
        driver.answers.putOneUncancelable(driver.shared.io, flight) catch unreachable;
        driver.waiter.wake.set(driver.shared.io);
    }

    // Settles one reply or the earliest timer, whichever comes first, or returns when another
    // call may have ended the job.
    fn wait(driver: *Driver) Error!void {
        const shared = driver.shared;
        const io = shared.io;
        var first: ?usize = null;
        for (driver.timers.items, 0..) |item, at| {
            if (first == null or item.deadline.compare(.lt, driver.timers.items[first.?].deadline)) first = at;
        }
        const timeout: Io.Timeout = if (first) |at| .{ .deadline = driver.timers.items[at].deadline } else .none;
        while (true) {
            // Reset before reading the queue. A worker that races the read sets it again.
            driver.waiter.wake.reset();
            if (shared.generation.load(.acquire) != driver.seen) return;
            var ready: [1]*Flight = undefined;
            const count = driver.answers.get(io, &ready, 0) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Closed => unreachable,
            };
            if (count != 0) {
                defer driver.end(ready[0]);
                return driver.settle(ready[0].token, try ready[0].reply);
            }
            driver.waiter.wake.waitTimeout(io, timeout) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Timeout => {
                    const timer = driver.timers.orderedRemove(first.?);
                    if (timer.load) try shared.reload();
                    return driver.settle(timer.token, fired);
                },
            };
        }
    }

    fn settle(driver: *Driver, token: u64, reply: []const u8) Error!void {
        const entered = driver.shared.enter();
        defer driver.shared.leave(entered);
        var status = c.zembed_job_settle(driver.job, token, core.str(reply));
        // A message that is no text cannot cross as JSON, so the call fails without one.
        if (status == c.ZEMBED_STATUS_INVALID_JSON) status = c.zembed_job_settle(driver.job, token, core.str(failed));
        return core.checkCell(Error, status);
    }
};

/// The JSON that settles an action's answer. A value that is no JSON fails the call.
pub fn written(arena: Allocator, answer: zembed.Answer) []const u8 {
    return switch (answer) {
        .value => |value| text: {
            json.valid(arena, value) catch break :text Driver.failed;
            break :text arena.print("{{\"value\":{s}}}", .{value}) catch Driver.failed;
        },
        .message => |message| arena.print("{{\"message\":{f}}}", .{std.json.fmt(message, .{})}) catch Driver.failed,
    };
}

fn fetched(arena: Allocator, reply: Runtime.Network.Reply) []const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    writeFetched(&out.writer, reply) catch return Driver.failed;
    return out.written();
}

fn writeFetched(out: *Io.Writer, reply: Runtime.Network.Reply) Io.Writer.Error!void {
    var object = try json.Object.begin(out);
    switch (reply) {
        .message => |message| {
            try object.field("status", @as(u16, 0));
            try object.field("message", message);
        },
        .response => |response| {
            try object.field("status", response.status);
            try object.field("location", response.location);
            try object.name("body");
            try json.base64(out, response.body);
        },
    }
    try object.end();
}

/// Drives a job that ends by itself and returns its result's text, which lives in `arena`.
pub fn drive(shared: *host.Shared, job: *c.zembed_job, sink: Sink, arena: Allocator) Error![]const u8 {
    var driver: Driver = undefined;
    driver.init(shared, job);
    defer driver.deinit();
    return switch (try driver.run(sink)) {
        .done => |result| arena.dupe(u8, result),
        .idle => error.Unsupported,
    };
}

/// Releases a job and wakes every drive, since the views the job lent expire with it.
pub fn release(shared: *host.Shared, job: *c.zembed_job) void {
    const entered = shared.enter();
    c.zembed_job_release(job);
    shared.leave(entered);
    shared.wake();
}

/// A finished shell or Python run. Both streams borrow from the result until deinit.
pub const Execution = struct {
    exit_code: u8,
    stdout: []const u8,
    stderr: []const u8,
    arena: Arena,

    pub fn deinit(self: *Execution) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Drives a shell or Python job to its end and releases it.
pub fn script(shared: *host.Shared, job: *c.zembed_job) Runtime.Admission!Execution {
    defer release(shared, job);
    const Wire = struct { exitCode: u8, stderr: json.Text, stdout: json.Text };
    var arena: Arena = .init(shared.gpa);
    errdefer arena.deinit();
    var driver: Driver = undefined;
    driver.init(shared, job);
    defer driver.deinit();
    const stop = driver.run(.{}) catch |err|
        // Only a close cancels a script.
        return core.narrow(Runtime.Admission, error.Closed, err);
    if (stop != .done) return error.Unsupported;
    const wire = try json.parse(Wire, arena.allocator(), stop.done);
    return .{ .exit_code = wire.exitCode, .stdout = wire.stdout.bytes, .stderr = wire.stderr.bytes, .arena = arena };
}

/// Runs a fresh module under a view's grants.
pub fn exec(link: host.Link, source: []const u8, options: Runtime.Exec) ExecError!Run {
    const shared = link.shared;
    try shared.io.checkCancel();
    var job: ?*c.zembed_job = null;
    {
        try json.context(shared.gpa, options.context);
        try json.distinct(options.bytes);
        var text: Io.Writer.Allocating = .init(shared.gpa);
        defer text.deinit();
        writeExec(&text.writer, options) catch return error.OutOfMemory;
        const raw = try link.acquire();
        defer link.release();
        const entered = shared.enter();
        defer shared.leave(entered);
        const status = c.zembed_runtime_exec(raw, core.str(source), core.str(text.written()), &job);
        try core.check(ExecError, error.Unsupported, status);
    }
    defer release(shared, job.?);
    const sink: Sink = .{ .context = options.event_context, .deliver = options.on_event };
    return conclude(shared, job.?, sink, options.diagnostics);
}

/// Drives a run to its result and splits it into the run or its stop.
pub fn conclude(shared: *host.Shared, job: *c.zembed_job, sink: Sink, diagnostics: ?*Diagnostics) ExecError!Run {
    var arena: Arena = .init(shared.gpa);
    defer arena.deinit();
    const text = drive(shared, job, sink, arena.allocator()) catch |err|
        return core.narrow(ExecError, error.Unsupported, err);
    return finish(shared.gpa, text, diagnostics);
}

fn writeExec(out: *Io.Writer, options: Runtime.Exec) Io.Writer.Error!void {
    var object = try json.Object.begin(out);
    try object.field("id", options.id);
    try object.raw("context", options.context);
    try json.bytes(&object, options.bytes);
    try object.field("tools", options.tools);
    try json.scopeLimits(&object, options.limits);
    try object.end();
}

/// Runs one custom action's handler on the caller's thread and returns its own answer.
pub fn invoke(link: host.Link, options: Runtime.Invoke) (Runtime.Admission || Io.Cancelable)!zembed.Answer {
    const shared = link.shared;
    try shared.io.checkCancel();
    if (options.input) |input| try json.valid(shared.gpa, input);
    var job: ?*c.zembed_job = null;
    {
        const raw = try link.acquire();
        defer link.release();
        const entered = shared.enter();
        defer shared.leave(entered);
        const status = c.zembed_runtime_invoke(raw, core.str(options.name), core.str(options.input orelse ""), &job);
        try core.check(Runtime.Admission, error.Unsupported, status);
    }
    defer release(shared, job.?);
    var driver: Driver = undefined;
    driver.init(shared, job.?);
    defer driver.deinit();
    return driver.answer(options) catch |err|
        return core.narrow(Runtime.Admission || Io.Cancelable, error.Unsupported, err);
}
