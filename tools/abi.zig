//! Writes each SDK's copy of `src/abi/contract.zon`: `abi CONTRACT ROOT [--check]`. With
//! `--check` it writes nothing and fails when a committed file differs from its contract.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const Coded = struct { code: u32, name: []const u8 };
/// One status's error: the name a runtime call raises (`Driver` raises the cell's), the name a
/// cell call raises, and its message.
const Fold = struct { status: []const u8, host: []const u8, cell: []const u8, message: []const u8 };
const Bound = struct { name: []const u8, value: u64 };
const Contract = struct {
    file_errors: []const Coded,
    file_ops: []const []const u8,
    backend_ops: []const []const u8,
    backend_failures: []const []const u8,
    states: []const []const u8,
    live_records: []const []const u8,
    live_actions: []const []const u8,
    store_outcomes: []const []const u8,
    limits: []const []const u8,
    libraries: []const []const u8,
    events: []const []const u8,
    reserved_tools: []const []const u8,
    reserved_names: []const []const u8,
    statuses: []const []const u8,
    incompatibilities: []const []const u8,
    errors: []const Fold,
    bounds: []const Bound,
    surface: []const Concept,
};

/// A public name every SDK shows. A type keeps its PascalCase name, and a call or field takes
/// each SDK's casing.
const Concept = struct {
    name: []const u8,
    kind: enum { call, field, type } = .call,
    /// SDKs that lack the concept. The contract gives each reason.
    missing: []const []const u8 = &.{},
};

const Sdk = struct {
    name: []const u8,
    dir: []const u8,
    ext: []const u8,
    call: Case,
    field: Case,
    /// Declarations that define a call, a field and a type, with `@` for the name.
    calls: []const []const u8,
    fields: []const []const u8,
    types: []const []const u8,
};
const sdks = [_]Sdk{
    .{
        .name = "zig",
        .dir = "src/sdk",
        .ext = ".zig",
        .call = .camel,
        .field = .snake,
        .calls = &.{"fn @("},
        .fields = &.{ " @:", "fn @(" },
        .types = &.{"const @ = "},
    },
    .{
        .name = "rust",
        .dir = "bindings/rust/src",
        .ext = ".rs",
        .call = .snake,
        .field = .snake,
        .calls = &.{ "fn @(", "fn @<" },
        .fields = &.{ "pub @:", "fn @(" },
        .types = &.{ "struct @", "enum @", "type @", "trait @", "mod @" },
    },
    .{
        .name = "swift",
        .dir = "bindings/swift/Sources",
        .ext = ".swift",
        .call = .camel,
        .field = .camel,
        .calls = &.{ "func @(", "func @<" },
        .fields = &.{ "let @:", "var @:", "func @(" },
        .types = &.{ "struct @", "class @", "enum @", "typealias @" },
    },
    .{
        .name = "ts",
        .dir = "bindings/ts/src",
        .ext = ".ts",
        .call = .camel,
        .field = .camel,
        .calls = &.{ "function @(", " @(", " @<", "@: (" },
        .fields = &.{ " @:", "readonly @", "get @(" },
        .types = &.{ "type @", "class @", "namespace @", "function @(", "* as @" },
    },
};

const Output = struct { path: []const u8, write: *const fn (*Writer, Contract) Writer.Error!void };
const outputs = [_]Output{
    .{ .path = "include/zembed.h", .write = writeC },
    .{ .path = "src/abi/abi.zig", .write = writeZig },
    .{ .path = "bindings/rust/src/abi.rs", .write = writeRust },
    .{ .path = "bindings/ts/src/internal/Abi.ts", .write = writeTs },
    .{ .path = "bindings/swift/Sources/Zembed/ABI.swift", .write = writeSwift },
    // The Zig package translates its own copy, so it needs no file outside its directory.
    .{ .path = "bindings/zig/include/zembed.h", .write = writeC },
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const check = args.len == 4 and std.mem.eql(u8, args[3], "--check");
    if (args.len != 3 and !check) {
        std.debug.print("usage: abi CONTRACT ROOT [--check]\n", .{});
        std.process.exit(2);
    }
    const cwd = std.Io.Dir.cwd();
    const text = try cwd.readFileAllocOptions(io, args[1], arena, .limited(1 << 20), .of(u8), 0);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const contract = try std.zon.parse.fromSlice(Contract, .{
        .gpa = init.gpa,
        .arena = arena,
        .source = text,
        .diagnostics = &diagnostics,
    });
    validate(contract);
    var stale: u32 = 0;
    for (outputs) |output| {
        var out: Writer.Allocating = .init(arena);
        try output.write(&out.writer, contract);
        const path = try std.fs.path.join(arena, &.{ args[2], output.path });
        if (check) {
            const old = cwd.readFileAlloc(io, path, arena, .limited(1 << 20)) catch "";
            if (!std.mem.eql(u8, old, out.written())) {
                std.debug.print("{s} differs from {s}: run zig build abi\n", .{ path, args[1] });
                stale += 1;
            }
            continue;
        }
        if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(io, dir);
        try cwd.writeFile(io, .{ .sub_path = path, .data = out.written() });
    }
    if (check) stale += try checkSurface(io, arena, args[2], contract.surface);
    if (stale != 0) std.process.exit(1);
}

// Each SDK must declare every concept it does not list as missing, and none it lists.
fn checkSurface(io: std.Io, arena: Allocator, root: []const u8, surface: []const Concept) !u32 {
    assert(surface.len > 0);
    var problems: u32 = 0;
    for (sdks) |sdk| {
        const text = try sources(io, arena, root, sdk);
        assert(text.len > 0);
        for (surface) |concept| {
            const found = try declares(arena, text, sdk, concept);
            const missing = for (concept.missing) |name| {
                if (std.mem.eql(u8, name, sdk.name)) break true;
            } else false;
            if (found == missing) {
                const verb = if (found) "declares" else "lacks";
                std.debug.print("{s} {s} {s}: update .surface in the contract\n", .{ sdk.name, verb, concept.name });
                problems += 1;
            }
        }
    }
    return problems;
}

// Joins an SDK's non-test sources.
fn sources(io: std.Io, arena: Allocator, root: []const u8, sdk: Sdk) ![]const u8 {
    const cwd = std.Io.Dir.cwd();
    var dir = try cwd.openDir(io, try std.fs.path.join(arena, &.{ root, sdk.dir }), .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    var out: Writer.Allocating = .init(arena);
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, sdk.ext)) continue;
        if (std.mem.indexOf(u8, entry.path, ".test.") != null) continue;
        const text = try dir.readFileAlloc(io, entry.path, arena, .limited(8 << 20));
        try out.writer.writeAll(text);
        try out.writer.writeByte('\n');
    }
    return out.written();
}

fn declares(arena: Allocator, text: []const u8, sdk: Sdk, concept: Concept) !bool {
    const patterns, const name = switch (concept.kind) {
        .call => .{ sdk.calls, try arena.print("{f}", .{cased(concept.name, sdk.call)}) },
        .field => .{ sdk.fields, try arena.print("{f}", .{cased(concept.name, sdk.field)}) },
        .type => .{ sdk.types, concept.name },
    };
    for (patterns) |pattern| {
        const at = std.mem.indexOfScalar(u8, pattern, '@').?;
        const needle = try std.mem.concat(arena, u8, &.{ pattern[0..at], name, pattern[at + 1 ..] });
        if (std.mem.indexOf(u8, text, needle) != null) return true;
    }
    return false;
}

// A duplicate code or name would give one value two readings in some SDK.
fn validate(contract: Contract) void {
    assert(contract.file_errors.len > 0);
    assert(contract.bounds.len > 0);
    assert(contract.incompatibilities.len > 0);
    for (contract.incompatibilities) |reason| assert(incompatibleStatus(contract, reason) != null);
    // One row per status after `Ok`, in status order. A payload's name needs the cell's error.
    assert(contract.errors.len + 1 == contract.statuses.len);
    for (contract.errors, contract.statuses[1..]) |row, name| {
        assert(std.mem.eql(u8, row.status, name));
        assert(row.message.len > 0);
        assert(std.mem.indexOfScalar(u8, row.message, '\'') == null);
        assert((incompatibility(contract, name) != null) == std.mem.eql(u8, row.cell, "Incompatible"));
        assert(!std.mem.eql(u8, row.cell, "Driver"));
        if (payload(row.cell)) assert(std.mem.eql(u8, row.host, "Driver"));
    }
    assert(std.mem.eql(u8, other(contract).status, "Other"));
    for (contract.file_errors, 0..) |a, i| {
        assert(a.code > 3);
        for (contract.file_errors[i + 1 ..]) |b| {
            assert(a.code != b.code);
            assert(!std.mem.eql(u8, a.name, b.name));
        }
    }
}

/// Whether an error of this name carries a value, so only a cell's error holds it.
fn payload(name: []const u8) bool {
    return std.mem.eql(u8, name, "StaleSnapshot") or std.mem.eql(u8, name, "Incompatible");
}

/// The row an unknown status reads as.
fn other(contract: Contract) Fold {
    for (contract.errors) |row| {
        if (std.mem.eql(u8, row.status, "Other")) return row;
    }
    unreachable;
}

/// The name a status raises in Swift's one enum: the cell's where the runtime call raises it.
fn swiftName(row: Fold, cell: bool) []const u8 {
    if (cell or std.mem.eql(u8, row.host, "Driver")) return row.cell;
    return row.host;
}

/// The code of the status that reports `reason`, named `Incompatible` plus the reason.
fn incompatibleStatus(contract: Contract, reason: []const u8) ?usize {
    for (contract.statuses, 0..) |name, code| {
        if (!std.mem.startsWith(u8, name, "Incompatible")) continue;
        if (std.mem.eql(u8, name["Incompatible".len..], reason)) return code;
    }
    return null;
}

/// The reason a status reports, or null for a status that names no incompatibility.
fn incompatibility(contract: Contract, status: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, status, "Incompatible")) return null;
    for (contract.incompatibilities) |reason| {
        if (std.mem.eql(u8, status["Incompatible".len..], reason)) return reason;
    }
    return null;
}

const Case = enum { snake, upper, camel, kebab };

/// Writes a PascalCase name in another case. Dots and dashes split words too.
fn cased(name: []const u8, case: Case) Cased {
    return .{ .name = name, .case = case };
}

const Cased = struct {
    name: []const u8,
    case: Case,

    pub fn format(self: Cased, out: *Writer) Writer.Error!void {
        assert(self.name.len > 0);
        var upper_next = false;
        for (self.name, 0..) |c, i| {
            if (c == '.' or c == '-' or c == '_') {
                switch (self.case) {
                    .snake, .upper => try out.writeByte('_'),
                    .kebab => try out.writeByte('-'),
                    .camel => upper_next = true,
                }
                continue;
            }
            const boundary = std.ascii.isUpper(c) and i > 0;
            if (boundary and self.case != .camel) try out.writeByte(if (self.case == .kebab) '-' else '_');
            const lower = std.ascii.toLower(c);
            try out.writeByte(switch (self.case) {
                .upper => std.ascii.toUpper(c),
                .camel => if (i == 0) lower else if (upper_next) std.ascii.toUpper(c) else c,
                .snake, .kebab => lower,
            });
            upper_next = false;
        }
    }
};

fn writeSwiftError(out: *Writer, c: Contract, row: Fold, name: []const u8) Writer.Error!void {
    if (incompatibility(c, row.status)) |reason| return out.print(".incompatible(.{f})", .{cased(reason, .camel)});
    if (std.mem.eql(u8, name, "StaleSnapshot")) return out.writeAll(".staleSnapshot(\"\")");
    return out.print(".{f}", .{cased(name, .camel)});
}

/// Writes a number with `_` between groups of three digits, as clippy and zig fmt read best.
fn grouped(value: u64) Grouped {
    return .{ .value = value };
}

const Grouped = struct {
    value: u64,

    pub fn format(self: Grouped, out: *Writer) Writer.Error!void {
        var digits: [24]u8 = undefined;
        const text = std.fmt.bufPrint(&digits, "{d}", .{self.value}) catch unreachable;
        assert(text.len > 0);
        if (text.len < 5) return out.writeAll(text);
        for (text, 0..) |c, i| {
            if (i != 0 and (text.len - i) % 3 == 0) try out.writeByte('_');
            try out.writeByte(c);
        }
    }
};

const api =
    \\
    \\#include <stdbool.h>
    \\#include <stddef.h>
    \\
    \\// The runtime core's C ABI (specs/core/006-host-abi). Options, events, work, states and
    \\// results cross as JSON in the TypeScript SDK's shapes. Each call returns a status above.
    \\
    \\// Bytes the caller lends for the length of one call.
    \\typedef struct { const uint8_t *ptr; size_t len; } zembed_str;
    \\// Bytes the core allocated for the caller, who frees them with zembed_free.
    \\typedef struct { uint8_t *ptr; size_t len; } zembed_buf;
    \\
    \\// A runtime or one of its scoped views.
    \\typedef struct zembed_runtime zembed_runtime;
    \\typedef struct zembed_session zembed_session;
    \\typedef struct zembed_live zembed_live;
    \\typedef struct zembed_store zembed_store;
    \\typedef struct zembed_sink zembed_sink;
    \\// A fresh run, a session turn or a cell, which the host drives by step and settle.
    \\typedef struct zembed_job zembed_job;
    \\
    \\// Synchronous sources. A null reader keeps the core's default. The core calls them on the
    \\// thread that steps a job, and the context outlives the runtime.
    \\typedef struct {
    \\  uint32_t size;
    \\  void *context;
    \\  double (*wall)(void *context);
    \\  double (*monotonic)(void *context);
    \\  double (*number)(void *context);
    \\  bool (*bytes)(void *context, uint8_t *out, size_t len);
    \\  // Answers a synchronous action with 0 and a JSON value, 1 and a message, or 2 for a
    \\  // failure the core reports as "Tool failed". The reply stays valid until the next call
    \\  // on this context.
    \\  int32_t (*sync_tool)(void *context, zembed_str name, zembed_str input, zembed_str *reply);
    \\  // Serves an fs tool's storage. Bits 8 and up of `op` hold the backend's index: 0 for
    \\  // `backend`, or its place in `mounts`. A change's path ends with a zero byte and the
    \\  // operation ID of the guest call that makes it, empty outside a journaled call.
    \\  uint32_t (*backend)(void *context, uint32_t op, const uint8_t *path, uint32_t path_len,
    \\                      const uint8_t *arg, uint32_t arg_len, zembed_sink *sink);
    \\  // The bytes of each file the options name by `slot`, read only during the create call.
    \\  const zembed_str *files;
    \\  uint32_t files_len;
    \\} zembed_host;
    \\
    \\int32_t zembed_runtime_create(zembed_str options, const zembed_host *host, zembed_runtime **out);
    \\int32_t zembed_runtime_open(zembed_str options, const zembed_host *host, zembed_store *store, zembed_runtime **out);
    \\int32_t zembed_store_memory(zembed_store **out);
    \\int32_t zembed_store_open(const char *path, const uint8_t *key, zembed_store **out);
    \\uint8_t *zembed_sink_reserve(zembed_sink *sink, uint32_t len);
    \\void zembed_store_release(zembed_store *store);
    \\int32_t zembed_runtime_capabilities(zembed_runtime *view, zembed_buf *out);
    \\int32_t zembed_runtime_scope(zembed_runtime *view, zembed_str options, zembed_runtime **out);
    \\void zembed_runtime_revoke(zembed_runtime *view);
    \\void zembed_runtime_close(zembed_runtime *runtime);
    \\void zembed_runtime_release(zembed_runtime *view);
    \\// The runtime's store id as a JSON string, or null without a store.
    \\int32_t zembed_runtime_id(zembed_runtime *view, zembed_buf *out);
    \\// Why the last restore refused its snapshot's locales, such as "locale fr extra", or empty.
    \\int32_t zembed_runtime_refusal(zembed_runtime *view, zembed_buf *out);
    \\int32_t zembed_runtime_declarations(zembed_runtime *view, zembed_buf *out);
    \\int32_t zembed_runtime_fs(zembed_runtime *view, zembed_str action, zembed_str input, zembed_buf *out);
    \\// The owner's network receipts: "uncertain" lists lost hops, "reconcile" settles one.
    \\int32_t zembed_runtime_net(zembed_runtime *runtime, zembed_str action, zembed_str input, zembed_buf *out);
    \\int32_t zembed_runtime_fs_bytes(zembed_runtime *view, zembed_str action, zembed_str input, zembed_str data, zembed_buf *out);
    \\// A host allocation a binary read fills. The core asks once, for the exact length, and
    \\// `allocate` must not reenter the core.
    \\typedef struct { void *context; uint8_t *(*allocate)(void *context, uint32_t len); } zembed_reserve;
    \\// A binary write's outcome: status 0 for committed and 1 for a conflict, the new version
    \\// and the path the volume wrote.
    \\typedef struct {
    \\  uint32_t status;
    \\  uint32_t revision;
    \\  uint8_t incarnation[16];
    \\  uint32_t path_len;
    \\  uint8_t path[ZEMBED_MAX_PATH];
    \\} zembed_commit;
    \\// A binary stat. `type` is 0 for a file, 1 for a directory and 2 for a symbolic link.
    \\typedef struct {
    \\  double atime_ms, mtime_ms, ctime_ms, birthtime_ms;
    \\  uint32_t size, type, mode, nlink, uid, gid;
    \\} zembed_stat;
    \\// File calls with no JSON. A read or listing with a reservation copies into it once.
    \\// Without one, `out` borrows the volume's bytes until the next call on the runtime, which
    \\// only a single-threaded host can rely on. `length` UINT32_MAX reads to the end. A write's
    \\// `mode` is 0 to create or replace, 1 to create, 2 to replace and 3 to append.
    \\int32_t zembed_runtime_fs_read(zembed_runtime *view, zembed_str path, uint64_t offset, uint32_t length, const zembed_reserve *reserve, zembed_str *out);
    \\int32_t zembed_runtime_fs_write(zembed_runtime *view, uint32_t mode, zembed_str path, zembed_str data, zembed_commit *out);
    \\int32_t zembed_runtime_fs_stat(zembed_runtime *view, zembed_str path, uint32_t follow, zembed_stat *out);
    \\int32_t zembed_runtime_fs_readdir(zembed_runtime *view, zembed_str path, const zembed_reserve *reserve, zembed_str *out);
    \\// Runs a shell script as `sh -c`, in a job that zembed_job_step drives. A read of an
    \\// unloaded lazy file reports a "load" work item, a call of one of the view's tools a "tool"
    \\// and a request a "fetch". Otherwise each step runs one slice and reports "slice", and a close
    \\// between steps ends the job with Closed. The result is {exitCode, stderr, stdout}.
    \\int32_t zembed_runtime_sh(zembed_runtime *view, zembed_str source, zembed_job **out);
    \\// Reports each command a shell script can run, without running any, as JSON
    \\// {complete, runnable, syntax, commands}. Each command has {line, name, argv, kind,
    \\// reason, options, paths, urls}. `kind` is builtin, function, utility, tool, unknown,
    \\// dynamic or redirection. An unknown command goes to the host in spawn and ends with status
    \\// 127 in exec. `options` is JSON {"exec", "hostCommands"}, both optional, or empty.
    \\// `hostCommands` lists the commands spawn leaves to the host, which report as unknown.
    \\// With `exec` true, a list is refused as unsupported.
    \\int32_t zembed_runtime_sh_inspect(zembed_runtime *view, zembed_str source, zembed_str options, zembed_buf *out);
    \\// Runs Python as `python -c`, as zembed_runtime_sh runs a script. `options` is JSON
    \\// {"stdin", "argv"}, both optional, or empty.
    \\int32_t zembed_runtime_py(zembed_runtime *view, zembed_str source, zembed_str options, zembed_job **out);
    \\int32_t zembed_runtime_exec(zembed_runtime *view, zembed_str source, zembed_str options, zembed_job **out);
    \\int32_t zembed_runtime_invoke(zembed_runtime *view, zembed_str name, zembed_str input, zembed_job **out);
    \\// Spawn options select language "js" (default), "sh" or "py". Scripts accept stdin, argv,
    \\// deterministic and answers. Only JavaScript supports raw snapshot restore.
    \\int32_t zembed_runtime_spawn(zembed_runtime *runtime, zembed_str source, zembed_str options, zembed_job **out);
    \\int32_t zembed_runtime_spawn_reusing(zembed_runtime *runtime, zembed_str source, zembed_str options, zembed_job *previous, zembed_job **out);
    \\int32_t zembed_runtime_restore(zembed_runtime *runtime, zembed_str snapshot, zembed_str options, zembed_job **out);
    \\// Restore a checkpoint with the same language. Step delivers replies in order.
    \\// Replies are a JSON array of {id, value or message, now?}, or empty.
    \\int32_t zembed_runtime_restore_checkpoint(zembed_runtime *runtime, zembed_str language, zembed_str checkpoint, zembed_str replies, zembed_job **out);
    \\int32_t zembed_session_create(zembed_runtime *runtime, zembed_str options, zembed_session **out);
    \\int32_t zembed_session_restore(zembed_runtime *runtime, zembed_str snapshot, zembed_str options, zembed_session **out);
    \\int32_t zembed_session_exec(zembed_session *session, zembed_str source, zembed_str options, zembed_job **out);
    \\int32_t zembed_session_spawn(zembed_session *session, zembed_str source, zembed_str options, zembed_job **out);
    \\int32_t zembed_session_snapshot(zembed_session *session, zembed_buf *out);
    \\int32_t zembed_session_current(zembed_session *session, zembed_job **out);
    \\// Refuses every later call as Closed, or returns Busy while a turn holds the session. A
    \\// session also closes when its host releases a manual turn at a pause or wait.
    \\int32_t zembed_session_close(zembed_session *session);
    \\void zembed_session_release(zembed_session *session);
    \\// Runs what the core can do itself and writes {progress, events, work, state?, result?}.
    \\int32_t zembed_job_step(zembed_job *job, zembed_buf *out);
    \\// Settles one work token with {value}, {message}, {fired} or {status, location, body}.
    \\// {failed: true} reports a failed tool or fetch as "Tool failed", and {unsupported: true}
    \\// a fetch the host cannot send. A fetch's body may stop one byte past max_body_bytes,
    \\// which the core reports as "Limit".
    \\int32_t zembed_job_settle(zembed_job *job, uint64_t token, zembed_str reply);
    \\// The last idle pass with its events, or the stop after a call.
    \\int32_t zembed_job_state(zembed_job *job, zembed_buf *out);
    \\// One consumer per job. Read after each resolve, reject or proceed. A first read or
    \\// a report without removed replaces all slots with pending. Otherwise retire the
    \\// zero-based slots in removed without shifting, then append pending. Other fields
    \\// replace their previous values. A job_state read never advances this cursor.
    \\int32_t zembed_job_delta(zembed_job *job, zembed_buf *out);
    \\// The result the done step reported, which every later step repeats.
    \\int32_t zembed_job_result(zembed_job *job, zembed_buf *out);
    \\// Cancels an exec run, whose next step reports the cancelled result. A run that ended
    \\// keeps its result, and another job returns Unsupported.
    \\int32_t zembed_job_cancel(zembed_job *job);
    \\// A NaN `now` leaves a deterministic cell's clock where it is.
    \\int32_t zembed_job_resolve(zembed_job *job, uint32_t id, zembed_str value, double now);
    \\int32_t zembed_job_reject(zembed_job *job, uint32_t id, zembed_str message, double now);
    \\int32_t zembed_job_proceed(zembed_job *job);
    \\int32_t zembed_job_checkpoint(zembed_job *job, zembed_buf *out);
    \\int32_t zembed_job_snapshot(zembed_job *job, zembed_buf *out);
    \\int32_t zembed_job_answers(zembed_job *job, zembed_buf *out);
    \\void zembed_job_release(zembed_job *job);
    \\int32_t zembed_images_build(zembed_str scripts, zembed_buf *out);
    \\int32_t zembed_images_check(zembed_str image);
    \\// Keeps a backend's late answer to a request it answered Pending. `op` holds the place
    \\// in bits 8 and up, as the callback received it. It may land before the callback returns
    \\// Pending. An unawaited answer fails UnknownCall.
    \\int32_t zembed_backend_answer(zembed_runtime *runtime, uint32_t op, zembed_str path, zembed_str arg, uint32_t code, zembed_str reply);
    \\// Claims the live mount at `mount` for the view. Each claim fences the earlier ones.
    \\int32_t zembed_live_claim(zembed_runtime *view, zembed_str mount, zembed_live **out);
    \\// Runs effects in order and stops at the first failure. Each request is its op, expected
    \\// revision, ID length, path length and byte count as little-endian u32s, then the ID,
    \\// path and bytes. Each reply is its revision and length as u32s, then its bytes.
    \\int32_t zembed_live_execute(zembed_live *live, zembed_str requests, zembed_buf *out);
    \\void zembed_live_release(zembed_live *live);
    \\// A worker's decision: bits 0 to 4 of `flags` hold whether the binding, the epoch, the
    \\// request, the revision match and whether it appends. Returns a ZEMBED_LIVE_ACTION, or -1.
    \\int32_t zembed_live_decide(uint32_t flags, uint32_t record);
    \\// The JSON list of the libraries this build's image links, by their `lib` names.
    \\int32_t zembed_libraries(zembed_buf *out);
    \\void zembed_free(zembed_buf buf);
    \\
;

const banner = "Generated by `zig build abi` from src/abi/contract.zon. Do not edit.";

fn writeC(out: *Writer, c: Contract) Writer.Error!void {
    try out.print("// {s}\n#ifndef ZEMBED_H\n#define ZEMBED_H\n\n#include <stdint.h>\n\n", .{banner});
    try out.writeAll("// Statuses of a private volume or shell call. Codes 0 to 3 succeed.\n");
    for (c.file_errors) |e| try out.print("#define ZEMBED_FILE_{f} {d}u\n", .{ cased(e.name, .upper), e.code });
    try out.writeAll("\n// Operations of a private volume call.\n");
    for (c.file_ops, 0..) |name, i| try out.print("#define ZEMBED_OP_{f} {d}u\n", .{ cased(name, .upper), i });
    try out.writeAll("\n// Calls to a host fs backend.\n");
    for (c.backend_ops, 0..) |name, i| try out.print("#define ZEMBED_BACKEND_OP_{f} {d}u\n", .{ cased(name, .upper), i });
    try out.writeAll("\n// Replies of a host fs backend.\n");
    for (c.backend_failures, 0..) |name, i| try out.print("#define ZEMBED_BACKEND_{f} {d}u\n", .{ cased(name, .upper), i });
    try out.writeAll("\n// A cell's stop after a step.\n");
    for (c.states, 0..) |name, i| try out.print("#define ZEMBED_STATE_{f} {d}\n", .{ cased(name, .upper), i });
    try out.writeAll("\n// A live mount worker's journal entry, and its decision.\n");
    for (c.live_records, 0..) |name, i| try out.print("#define ZEMBED_LIVE_RECORD_{f} {d}u\n", .{ cased(name, .upper), i });
    for (c.live_actions, 0..) |name, i| try out.print("#define ZEMBED_LIVE_ACTION_{f} {d}\n", .{ cased(name, .upper), i });
    try out.writeAll("\n// The resource that stopped a run.\n");
    for (c.limits, 0..) |name, i| try out.print("#define ZEMBED_LIMIT_{f} {d}u\n", .{ cased(name, .upper), i });
    try out.writeAll("\n// Results of a C ABI call.\n");
    for (c.statuses, 0..) |name, i| try out.print("#define ZEMBED_STATUS_{f} {d}\n", .{ cased(name, .upper), i });
    try out.writeAll("\n// Defaults and bounds.\n");
    for (c.bounds) |b| try out.print("#define ZEMBED_{f} {d}ull\n", .{ cased(b.name, .upper), b.value });
    try out.writeAll(api);
    try out.writeAll("\n#endif\n");
}

fn writeZig(out: *Writer, c: Contract) Writer.Error!void {
    try out.print("//! {s}\n\n", .{banner});
    try out.writeAll("/// Statuses of a private volume or shell call. Codes 0 to 3 succeed.\npub const file = struct {\n");
    for (c.file_errors) |e| try out.print("    pub const {f}: u32 = {d};\n", .{ cased(e.name, .snake), e.code });
    try out.writeAll("};\n\n/// Operations of a private volume call.\npub const op = struct {\n");
    for (c.file_ops, 0..) |name, i| try out.print("    pub const {f}: u32 = {d};\n", .{ cased(name, .snake), i });
    try out.writeAll("};\n\n/// Calls to a host fs backend.\npub const backend_op = struct {\n");
    for (c.backend_ops, 0..) |name, i| try out.print("    pub const {f}: u32 = {d};\n", .{ cased(name, .snake), i });
    try out.writeAll("};\n\n/// Replies of a host fs backend.\npub const backend = struct {\n");
    for (c.backend_failures, 0..) |name, i| try out.print("    pub const {f}: u32 = {d};\n", .{ cased(name, .snake), i });
    try out.writeAll("};\n\n/// A cell's stop after a step.\npub const state = struct {\n");
    for (c.states, 0..) |name, i| try out.print("    pub const {f}: i32 = {d};\n", .{ cased(name, .snake), i });
    try out.writeAll("};\n\n/// A live mount worker's journal entry.\npub const live_record = struct {\n");
    for (c.live_records, 0..) |name, i| try out.print("    pub const {f}: u32 = {d};\n", .{ cased(name, .snake), i });
    try out.writeAll("};\n\n/// A live mount worker's decision.\npub const live_action = struct {\n");
    for (c.live_actions, 0..) |name, i| try out.print("    pub const {f}: i32 = {d};\n", .{ cased(name, .snake), i });
    try out.writeAll("};\n\n/// A JavaScript store's answer to an exchange.\npub const store_outcome = struct {\n");
    for (c.store_outcomes, 0..) |name, i| try out.print("    pub const {f}: u32 = {d};\n", .{ cased(name, .snake), i });
    try out.writeAll("};\n\n/// The resource that stopped a run.\npub const limit = struct {\n");
    for (c.limits, 0..) |name, i| try out.print("    pub const {f}: u32 = {d};\n", .{ cased(name, .snake), i });
    try out.writeAll("};\n\n/// Defaults and bounds.\npub const bounds = struct {\n");
    for (c.bounds) |b| try out.print("    pub const {s}: u64 = {f};\n", .{ b.name, grouped(b.value) });
    try out.writeAll("};\n\n");
    try writeZigNames(out, "Libraries a JavaScript tool selects.", "libraries", c.libraries);
    try writeZigNames(out, "Event types in a report.", "events", c.events);
    try writeZigNames(out, "Names a custom tool cannot take.", "reserved_tools", c.reserved_tools);
    try writeZigNames(out, "Names the guest proxy owns.", "reserved_names", c.reserved_names);
    try writeZigNames(out, "Results of a C ABI call, by code.", "statuses", c.statuses);
}

fn writeZigNames(out: *Writer, doc: []const u8, name: []const u8, names: []const []const u8) Writer.Error!void {
    assert(names.len > 0);
    try out.print("/// {s}\npub const {s} = [_][]const u8{{\n", .{ doc, name });
    for (names) |item| try out.print("    \"{s}\",\n", .{item});
    try out.writeAll("};\n");
}

fn writeRust(out: *Writer, c: Contract) Writer.Error!void {
    try out.print("//! {s}\n", .{banner});
    try out.writeAll("#![expect(dead_code, reason = \"Each SDK reads the part of the contract it uses.\")]\n\n");
    try out.writeAll("/// Operations of a private volume call.\npub(crate) mod op {\n");
    for (c.file_ops, 0..) |name, i| try out.print("    pub(crate) const {f}: u32 = {d};\n", .{ cased(name, .upper), i });
    try out.writeAll("}\n\n/// Calls to a host fs backend.\npub(crate) mod backend_op {\n");
    for (c.backend_ops, 0..) |name, i| try out.print("    pub(crate) const {f}: u32 = {d};\n", .{ cased(name, .upper), i });
    try out.writeAll("}\n\n/// Replies of a host fs backend.\npub(crate) mod backend {\n");
    for (c.backend_failures, 0..) |name, i| try out.print("    pub(crate) const {f}: u32 = {d};\n", .{ cased(name, .upper), i });
    try out.writeAll("}\n\n/// A cell's stop after a step.\npub(crate) mod state {\n");
    for (c.states, 0..) |name, i| try out.print("    pub(crate) const {f}: i32 = {d};\n", .{ cased(name, .upper), i });
    try out.writeAll("}\n\n/// A live mount worker's journal entry.\npub(crate) mod live_record {\n");
    for (c.live_records, 0..) |name, i| try out.print("    pub(crate) const {f}: u32 = {d};\n", .{ cased(name, .upper), i });
    try out.writeAll("}\n\n/// A live mount worker's decision.\npub(crate) mod live_action {\n");
    for (c.live_actions, 0..) |name, i| try out.print("    pub(crate) const {f}: i32 = {d};\n", .{ cased(name, .upper), i });
    try out.writeAll("}\n\n/// The resource that stopped a run.\npub(crate) mod limit {\n");
    for (c.limits, 0..) |name, i| try out.print("    pub(crate) const {f}: u32 = {d};\n", .{ cased(name, .upper), i });
    try out.writeAll("}\n\n/// Results of a C ABI call, by code.\npub(crate) mod status {\n");
    for (c.statuses, 0..) |name, i| try out.print("    pub(crate) const {f}: i32 = {d};\n", .{ cased(name, .upper), i });
    try out.writeAll("}\n\n/// Defaults and bounds.\npub(crate) mod bounds {\n");
    for (c.bounds) |b| try out.print("    pub(crate) const {f}: u64 = {f};\n", .{ cased(b.name, .upper), grouped(b.value) });
    try out.writeAll("}\n\n/// The error a private volume or shell status names, or `None` when it succeeds.\n");
    try out.writeAll("pub(crate) fn file_error(status: u32) -> Option<crate::runtime::HostError> {\n");
    try out.writeAll("    use crate::runtime::HostError;\n    match status {\n        0..=3 => None,\n");
    // The last arm reads every unknown status as Unsupported, so its own code needs no arm.
    for (c.file_errors) |e| {
        if (std.mem.eql(u8, e.name, "Unsupported")) continue;
        try out.print("        {d} => Some(HostError::{s}),\n", .{ e.code, e.name });
    }
    try out.writeAll("        _ => Some(HostError::Unsupported),\n    }\n}\n");
    try out.writeAll("\n/// The runtime error a status names, or `None` for success. An unknown status reads as\n");
    try out.writeAll("/// `Other`.\n#[rustfmt::skip]\n");
    try out.writeAll("pub(crate) fn host_error(code: i32) -> Option<crate::runtime::HostError> {\n");
    try out.writeAll("    use crate::runtime::HostError;\n    Some(match code {\n        status::OK => return None,\n");
    try writeRustArms(out, c, false);
    try out.writeAll("    })\n}\n\n/// The cell error a status names. Success never reaches it, and an unknown status reads as\n");
    try out.writeAll("/// `Other`.\n#[rustfmt::skip]\npub(crate) fn cell_error(code: i32) -> crate::Error {\n");
    try out.writeAll("    use crate::{Error, Incompatibility, Refusal};\n    match code {\n");
    try writeRustArms(out, c, true);
    try out.writeAll("    }\n}\n");
}

// One arm per error, with each status that raises it. The group of `Other` is the last arm, so
// its statuses need no pattern.
fn writeRustArms(out: *Writer, c: Contract, cell: bool) Writer.Error!void {
    const fallback = other(c);
    for (c.errors, 0..) |row, i| {
        if (sameRust(row, fallback, cell)) continue;
        const first = for (c.errors[0..i]) |earlier| {
            if (sameRust(earlier, row, cell)) break false;
        } else true;
        if (!first) continue;
        try out.print("        status::{f}", .{cased(row.status, .upper)});
        for (c.errors[i + 1 ..]) |member| {
            if (sameRust(member, row, cell)) try out.print("\n        | status::{f}", .{cased(member.status, .upper)});
        }
        try out.writeAll(" => ");
        try writeRustError(out, c, row, cell);
        try out.writeAll(",\n");
    }
    try out.writeAll("        _ => ");
    try writeRustError(out, c, fallback, cell);
    try out.writeAll(",\n");
}

fn sameRust(a: Fold, b: Fold, cell: bool) bool {
    if (!cell) return std.mem.eql(u8, a.host, b.host);
    if (std.mem.eql(u8, a.cell, "Incompatible")) return std.mem.eql(u8, a.status, b.status);
    return std.mem.eql(u8, a.cell, b.cell);
}

fn writeRustError(out: *Writer, c: Contract, row: Fold, cell: bool) Writer.Error!void {
    if (!cell) {
        if (std.mem.eql(u8, row.host, "Driver")) return out.writeAll("HostError::Driver(cell_error(code))");
        return out.print("HostError::{s}", .{row.host});
    }
    if (incompatibility(c, row.status)) |reason| return out.print("Error::Incompatible(Incompatibility::{s})", .{reason});
    if (std.mem.eql(u8, row.cell, "StaleSnapshot")) return out.writeAll("Error::StaleSnapshot(Refusal::default())");
    return out.print("Error::{s}", .{row.cell});
}

fn writeTs(out: *Writer, c: Contract) Writer.Error!void {
    try out.print("/** {s} @module */\n\n", .{banner});
    try out.writeAll("/** Errors of a private volume or shell status. Codes 0 to 3 succeed. */\nexport const fileErrors = {\n");
    for (c.file_errors) |e| try out.print("  {d}: '{f}',\n", .{ e.code, cased(e.name, .kebab) });
    try out.writeAll("} as const\n\n/** Operations of a private volume call. */\nexport const fileOps = {\n");
    for (c.file_ops, 0..) |name, i| try out.print("  {f}: {d},\n", .{ cased(name, .camel), i });
    try out.writeAll("} as const\n\n/** Calls to a host fs backend. */\nexport const backendOps = {\n");
    for (c.backend_ops, 0..) |name, i| try out.print("  {f}: {d},\n", .{ cased(name, .camel), i });
    try out.writeAll("} as const\n\n/** Replies of a host fs backend. */\nexport const backendReplies = {\n");
    for (c.backend_failures, 0..) |name, i| try out.print("  {f}: {d},\n", .{ cased(name, .camel), i });
    try out.writeAll("} as const\n\n/** A cell's stop after a step. */\nexport const states = {\n");
    for (c.states, 0..) |name, i| try out.print("  {f}: {d},\n", .{ cased(name, .camel), i });
    try out.writeAll("} as const\n\n/** A store's answer to an exchange, as the host reports it. */\nexport const storeOutcomes = {\n");
    for (c.store_outcomes, 0..) |name, i| try out.print("  {f}: {d},\n", .{ cased(name, .camel), i });
    try out.writeAll("} as const\n\n");
    try writeTsNames(out, "A live mount worker's journal entry, by code.", "liveRecords", c.live_records);
    try writeTsNames(out, "A live mount worker's decision, by code.", "liveActions", c.live_actions);
    try out.writeAll("\n/** The resource that stopped a run, as the guest wire spells it. */\nexport const limits = [");
    for (c.limits, 0..) |name, i| try out.print("{s}'{f}'", .{ if (i == 0) "" else ", ", cased(name, .camel) });
    try out.writeAll("] as const\n\n/** Defaults and bounds. */\nexport const bounds = {\n");
    for (c.bounds) |b| try out.print("  {f}: {d},\n", .{ cased(b.name, .camel), b.value });
    try out.writeAll("} as const\n\n");
    try writeTsNames(out, "Libraries a JavaScript tool selects.", "libraries", c.libraries);
    try writeTsNames(out, "Event types in a report.", "events", c.events);
    try writeTsNames(out, "Names a custom tool cannot take.", "reservedTools", c.reserved_tools);
    try writeTsNames(out, "Names the guest proxy owns.", "reservedNames", c.reserved_names);
    try out.writeAll("/** Results of a C ABI call, by code. */\nexport const statuses = [\n");
    for (c.statuses) |name| try out.print("  '{f}',\n", .{cased(name, .kebab)});
    try out.writeAll("] as const\n\n");
    try out.writeAll("/** Why a restore refuses a checkpoint another release wrote, by status code. */\n");
    try out.writeAll("export const incompatibilities = {\n");
    for (c.incompatibilities) |reason| {
        try out.print("  {d}: '{f}',\n", .{ incompatibleStatus(c, reason).?, cased(reason, .kebab) });
    }
    try out.writeAll("} as const\n\n/**\n");
    try out.writeAll(" * The error of each status, by code: the code a runtime call raises, or null where it raises\n");
    try out.writeAll(" * the cell's, the code a cell call raises and its message. An unknown status reads as `other`.\n");
    try out.writeAll(" */\nexport const errors = {\n");
    for (c.errors, 1..) |row, code| {
        try out.print("  {d}: {{\n    cell: '{f}',\n", .{ code, cased(row.cell, .kebab) });
        if (std.mem.eql(u8, row.host, "Driver")) {
            try out.writeAll("    host: null,\n");
        } else try out.print("    host: '{f}',\n", .{cased(row.host, .kebab)});
        try out.print("    message: '{s}',\n  }},\n", .{row.message});
    }
    try out.writeAll("} as const\n\n/** The codes a runtime call raises. */\nexport type HostCode =\n");
    try writeTsUnion(out, c, false);
    try out.writeAll("\n/** The codes a cell call raises. */\nexport type CellCode =\n");
    try writeTsUnion(out, c, true);
}

// Each code of one column once, in byte order, as the formatter keeps a long union.
fn writeTsUnion(out: *Writer, c: Contract, cell: bool) Writer.Error!void {
    var last: ?[]const u8 = null;
    while (true) {
        var next: ?[]const u8 = null;
        for (c.errors) |row| {
            const name = if (cell) row.cell else row.host;
            if (!cell and std.mem.eql(u8, name, "Driver")) continue;
            if (last) |l| if (!kebabLess(l, name)) continue;
            if (next) |n| if (!kebabLess(name, n)) continue;
            next = name;
        }
        last = next orelse return;
        try out.print("  | '{f}'\n", .{cased(last.?, .kebab)});
    }
}

// Orders two names by their kebab-case spelling.
fn kebabLess(a: []const u8, b: []const u8) bool {
    var left: [64]u8 = undefined;
    var right: [64]u8 = undefined;
    const x = std.fmt.bufPrint(&left, "{f}", .{cased(a, .kebab)}) catch unreachable;
    const y = std.fmt.bufPrint(&right, "{f}", .{cased(b, .kebab)}) catch unreachable;
    return std.mem.order(u8, x, y) == .lt;
}

// Matches the formatter: one line when it fits in 100 columns, otherwise one name per line.
fn writeTsNames(out: *Writer, doc: []const u8, name: []const u8, names: []const []const u8) Writer.Error!void {
    assert(names.len > 0);
    try out.print("/** {s} */\n", .{doc});
    var width: usize = "export const  = [] as const".len + name.len;
    for (names) |item| width += item.len + 4;
    if (width - 2 <= 100) {
        try out.print("export const {s} = [", .{name});
        for (names, 0..) |item, i| try out.print("{s}'{s}'", .{ if (i == 0) "" else ", ", item });
        return out.writeAll("] as const\n");
    }
    try out.print("export const {s} = [\n", .{name});
    for (names) |item| try out.print("  '{s}',\n", .{item});
    try out.writeAll("] as const\n");
}

fn writeSwift(out: *Writer, c: Contract) Writer.Error!void {
    try out.print("// {s}\n\n", .{banner});
    try out.writeAll("/// A failure to admit or drive a run. A runtime call and a cell call each name a status's\n");
    try out.writeAll("/// error by one column of the contract's `errors`, as Rust's `HostError` and `Error` do.\n");
    try out.writeAll("public enum HostError: Error, Equatable, Sendable {\n");
    for (c.errors, 0..) |row, i| {
        for ([_][]const u8{ swiftName(row, false), row.cell }, 0..) |name, column| {
            if (std.mem.eql(u8, name, "Incompatible")) continue;
            const seen = for (c.errors[0 .. i + 1], 0..) |earlier, j| {
                if (j == i and column == 0) break false;
                if (std.mem.eql(u8, swiftName(earlier, false), name)) break true;
                if (j < i and std.mem.eql(u8, earlier.cell, name)) break true;
            } else false;
            if (seen) continue;
            if (std.mem.eql(u8, name, "StaleSnapshot")) {
                try out.writeAll("  /// The build, image, workspace, grants or locales changed. The text names a locale\n");
                try out.writeAll("  /// refusal, such as `locale fr extra`, and is empty for any other cause.\n");
                try out.writeAll("  case staleSnapshot(String)\n");
            } else try out.print("  case {f}\n", .{cased(name, .camel)});
        }
    }
    try out.writeAll("  /// A restore refused a checkpoint another release wrote, for this reason.\n");
    try out.writeAll("  case incompatible(Incompatibility)\n");
    try out.writeAll("  /// Image setup failed. The text holds the setup error's name and message.\n");
    try out.writeAll("  case imageSetup(String)\n");
    try out.writeAll("  /// An invoked action failed with this message.\n  case action(String)\n}\n\n");
    try out.writeAll("/// The error a C ABI status names, or nil when it succeeds. A cell call reads the cell's name,\n");
    try out.writeAll("/// and an unknown status reads as `Other`.\n");
    try out.writeAll("func hostError(_ status: Int32, cell: Bool = false) -> HostError? {\n  switch status {\n  case 0: return nil\n");
    for (c.errors, 1..) |row, code| {
        const host = swiftName(row, false);
        if (std.mem.eql(u8, host, row.cell)) {
            try out.print("  case {d}: return ", .{code});
            try writeSwiftError(out, c, row, row.cell);
        } else {
            try out.print("  case {d}: return cell ? ", .{code});
            try writeSwiftError(out, c, row, row.cell);
            try out.writeAll(" : ");
            try writeSwiftError(out, c, row, host);
        }
        try out.writeAll("\n");
    }
    try out.writeAll("  default: return ");
    try writeSwiftError(out, c, other(c), other(c).cell);
    try out.writeAll("\n  }\n}\n\n");
    try out.writeAll("/// Why a restore refuses a checkpoint another release wrote (specs/core/010-versioning).\n");
    try out.writeAll("public enum Incompatibility: Equatable, Sendable {\n");
    for (c.incompatibilities) |reason| try out.print("  case {f}\n", .{cased(reason, .camel)});
    try out.writeAll("}\n\n");
    try out.writeAll("/// Libraries a JavaScript tool selects, by their tsconfig `lib` names.\npublic enum Library: String, Sendable {\n");
    for (c.libraries) |name| try out.print("  case {f} = \"{s}\"\n", .{ cased(name, .camel), name });
    try out.writeAll("}\n\n/// A live mount worker's journal entry for an effect's ID.\npublic enum LiveRecord: UInt32, Sendable {\n");
    for (c.live_records, 0..) |name, i| try out.print("  case {f} = {d}\n", .{ cased(name, .camel), i });
    try out.writeAll("}\n\n/// What a live mount worker does with one request.\npublic enum LiveAction: Int32, Sendable {\n");
    for (c.live_actions, 0..) |name, i| try out.print("  case {f} = {d}\n", .{ cased(name, .camel), i });
    try out.writeAll("}\n\n/// Defaults and bounds.\npublic enum Bounds {\n");
    for (c.bounds) |b| try out.print("  public static let {f}: UInt64 = {f}\n", .{ cased(b.name, .camel), grouped(b.value) });
    try out.writeAll("}\n");
}
