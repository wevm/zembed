//! The Zig SDK over Zembed's C library (`include/zembed.h`): runtimes with files, a shell,
//! Python and JavaScript, fresh runs, resumable cells and sessions. The library owns every rule,
//! default and refusal. This package writes its options, parses its replies, and runs the work
//! that a run leaves to its host on the caller's `std.Io`.
//!
//! Runs of one runtime take turns inside the library, as in the other SDKs, while their
//! actions, requests and timers run side by side.
//!
//! Differences from an SDK inside the engine, which no other SDK has either:
//! - A `Filesystem.Backend` has no `symlink`, `chmod`, `utimes`, `clock` or `attempt` hook. A
//!   guest's symbolic link, mode change or time change on such a mount fails as `Unsupported`.
//! - A synchronous action's `Invocation.runtime` refuses every call with `error.Closed`, and its
//!   ID is zero, since the library passes only the action's name and input.
//! - A `Store` is the library's own, in memory or in SQLite.
const std = @import("std");
const core = @import("core.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Arena = std.heap.ArenaAllocator;

pub const Runtime = @import("runtime.zig").Runtime;
pub const Cell = @import("cell.zig").Cell;
pub const Session = @import("session.zig").Session;
pub const Sessions = @import("session.zig").Sessions;
pub const Turn = @import("session.zig").Turn;
pub const Run = @import("run.zig").Run;
pub const Diagnostics = @import("run.zig").Diagnostics;
/// Private files that outlive a runtime, in memory or in SQLite.
pub const stores = @import("stores.zig");
/// A read-only fs backend that serves a GitHub repository at a pinned commit.
pub const github = @import("github.zig");
/// A mount whose files an outside worker owns, with claim epochs and effect IDs.
pub const live = @import("live.zig");
/// Setup images from trusted scripts, checked before a runtime starts cells from one.
pub const images = @import("images.zig");
/// The TypeScript declaration of a set of tools, without a runtime that holds them.
pub const declarations = @import("declarations.zig");

/// The spec version the linked library implements, which each checkpoint records.
pub const spec_version: u32 = core.c.ZEMBED_SPEC_VERSION;

/// Unset fields inherit the tool limit, then the library's ceiling.
pub const Limits = struct {
    memory_bytes: ?u64 = null,
    /// Zero inherits the ceiling. Each check adds 10,000 fuel to the initial 10,000.
    max_checks: ?u64 = null,
    /// Zero means no slicing. A tool slice bounds the interval between stops.
    slice: ?u64 = null,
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

/// The stop of a manual cell or turn. `State.limit` names the bound of a `limited` stop.
pub const Status = enum { waiting, paused, ok, failed, limited };
/// The bound that stopped a run.
pub const Limit = enum { fuel, memory_bytes, operations, output_bytes };

/// A restore refused a checkpoint another release wrote. The name reports why: another
/// checkpoint format, another spec version, or another engine fingerprint.
pub const Incompatible = error{ IncompatibleFormat, IncompatibleSpecVersion, IncompatibleFingerprint };

/// What a cell or session call can return.
pub const Error = Incompatible || error{
    Busy,
    CapabilityDenied,
    Closed,
    Corrupt,
    Diverged,
    InvalidImage,
    InvalidJson,
    InvalidLocale,
    InvalidReport,
    InvalidSnapshot,
    Limit,
    NotPaused,
    OutOfMemory,
    OwnershipLost,
    ReportLimit,
    SessionUnavailable,
    StaleSnapshot,
    Storage,
    TimerLimit,
    Uncertain,
    UnknownCall,
    Unsupported,
};

/// Every exec returns a `Run` or one of these errors. `Diagnostics` holds each stop's details.
pub const ExecError = Runtime.Admission || error{ Failed, Denied, Limited } || Io.Cancelable;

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
    /// checkpoint and a takeover issue the same ID, so a hand can deduplicate by it.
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
pub const EventKind = enum { all, audio, image, log, message, notice, store, text, timer, timer_cleared, tool, yield };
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

    pub fn kind(event: Event) EventKind {
        return switch (event) {
            .call => |call| if (call.timer_ms != null) .timer else .tool,
            .output => |item| switch (item) {
                .audio => .audio,
                .image => .image,
                .text => .text,
            },
            .cleared => .timer_cleared,
            .store => .store,
            .message => .message,
            .log => .log,
            .notice => .notice,
            .yield => .yield,
        };
    }
};
/// The full diagnostic includes the message and guest frames when the VM supplies them.
pub const Failure = struct { message: []const u8, stack: ?[]const u8 = null };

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
    /// same source, options and `deterministic`. A run that makes another call, reads the
    /// clock at another point or ends first returns `error.Diverged`. No tool or timer runs
    /// during the replay.
    answers: []const Cell.Answered = &.{},
    /// Names the run and starts each operation ID of its calls. A replay with `answers` takes
    /// the recorded run's ID, and returns `error.Diverged` without one. A checkpoint keeps it.
    /// An ID that holds `/` returns `error.Unsupported`. Null takes 16 random hex digits.
    id: ?[]const u8 = null,
    /// A finished cell of the same runtime whose memory the new cell may take. Spawn always
    /// deinits it.
    previous: ?*Cell = null,
};

/// A repeatable cell. `Date` and `performance.now()` read the runtime's clock in whole
/// milliseconds, and the cell records each reading in its answers. `Math.random` and crypto
/// bytes draw from `seed`. A snapshot keeps the clock and the generator.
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
    tools: ?[]const []const u8 = null,
    /// Only `exec` dispatches actions and events. A turn can narrow the session host.
    host: ?Host = null,
    /// Only `exec` fills it, when the turn returns `Failed`, `Denied` or `Limited`.
    diagnostics: ?*Diagnostics = null,
};

/// A manual interpreter takes the same replay prefix as a JavaScript cell.
pub const ScriptOptions = struct {
    deterministic: ?Deterministic = null,
    answers: []const Cell.Answered = &.{},
    stdin: []const u8 = "",
    argv: []const []const u8 = &.{},
    /// Shell commands that go to the host as `sh.command`, though the runtime provides them,
    /// such as `grep`, at most 64. Python refuses them with `error.Unsupported`.
    host_commands: []const []const u8 = &.{},
    /// Names the run, as for `Options.id`.
    id: ?[]const u8 = null,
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
    /// The stable operation ID, as on `Call.operation_id`.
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
            const input = std.json.parseFromSlice(Input, call.allocator, call.input, options) catch |err|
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
    /// Each event arrives once, one at a time. Event slices last through this call.
    on_event: ?*const fn (?*anyopaque, Event) Io.Cancelable!void = null,
};

/// Locale sets a host names instead of supplying files.
pub const locales = struct {
    /// Every locale the library embeds, for `JavaScriptOptions.locales`, by the one entry that
    /// names them all. Snapshots bind each tag as supplying the same files by hand does.
    pub const builtin: []const Runtime.Locale = &.{.{ .tag = "*", .bytes = "" }};
};

/// Configure JavaScript cells and sessions.
pub fn javascript(options: Runtime.JavaScriptOptions) Runtime.Tool {
    return .{ .js = options };
}

/// Register named actions. The runtime copies names and borrows callback contexts.
pub fn tool(options: Runtime.Custom) Runtime.Tool {
    return .{ .custom = options };
}

/// Let guests reach the hosts in `permissions.net` through `options.send`: JavaScript's
/// `fetch`, the shell's `curl` and Python's `urllib.request`. The runtime checks each hop,
/// including every redirect, before the transport sees it. `fetch` needs a web or Node image.
/// A host grant without this tool fails with `error.Unsupported`.
pub fn network(options: Runtime.Network) Runtime.Tool {
    return .{ .net = options };
}

/// Give guests `search`, which ranks the custom tool actions of a run's view for a query. A
/// harness can declare a few tools to its model and let scripts find the rest. A custom tool
/// named `search` beside it fails with `error.Unsupported`.
pub fn search() Runtime.Tool {
    return .search;
}

/// Install the /work tree without an interpreter. A backend replaces the private tree.
pub fn fs(options: Runtime.Filesystem) Runtime.Tool {
    return .{ .fs = options };
}

/// Install the shell and its utilities. A script reaches files with `fs` in its view, runs
/// `python3` with Python installed, calls a custom tool by its name, as `market.price ACME`,
/// and fetches with `curl` under a network tool.
pub fn sh() Runtime.Tool {
    return .sh;
}

/// Install Python. A source reaches files with `fs` in its view, calls a custom tool as
/// `tools.market.price("ACME")`, and fetches with `urllib.request` under a network tool. A
/// library built without Python refuses it with `error.Unsupported`.
pub fn python() Runtime.Tool {
    return .py;
}
