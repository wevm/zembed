//! JSON for the C ABI: options in, and events, states, work and answers out, in the
//! TypeScript SDK's shapes. Parsed slices live in the arena each call passes.
const std = @import("std");
const sdk = @import("sdk");
const assert = std.debug.assert;
const is_wasm = @import("builtin").cpu.arch.isWasm();
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Runtime = sdk.Runtime;
const Value = std.json.Value;
const Names = []const []const u8;

const parse_options: std.json.ParseOptions = .{
    .allocate = .alloc_always,
    .ignore_unknown_fields = true,
};

/// One custom action of the host. `Action.run` reaches the host through `owner`.
pub const Action = struct {
    owner: ?*anyopaque,
    /// The `tool.action` name the host's callback receives.
    qualified: []const u8,
};

/// The callbacks a parsed runtime needs from its exporter.
pub const Hooks = struct {
    owner: *anyopaque,
    run: *const fn (?*anyopaque, Io, sdk.Invocation) Io.Cancelable!sdk.Answer,
    send: *const fn (?*anyopaque, Io, Runtime.Network.Hop) Io.Cancelable!Runtime.Network.Reply,
    on_event: *const fn (?*anyopaque, sdk.Event) Io.Cancelable!void,
    /// The host's file storage by index: 0 for an fs tool's `backend`, or a mount's place.
    backend: ?*const fn (*anyopaque, u32) BackendError!Runtime.Filesystem.Backend = null,
    /// A GitHub repository the core serves itself at a place, fetching through the host.
    github: ?*const fn (*anyopaque, u32, sdk.github.Options) BackendError!Runtime.Filesystem.Backend = null,
    /// The worker of a live mount at a place, which the host's backend callback answers.
    worker: ?*const fn (*anyopaque, u32) BackendError!sdk.live.Worker = null,
    /// The bytes of files that name a slot. They outlive the create call.
    slots: []const []const u8 = &.{},
};

pub const BackendError = error{ OutOfMemory, Unsupported };

pub const Created = struct { create: Runtime.Create, lite: bool, restore: bool };

const Permissions = struct { read: ?Names = null, write: ?Names = null, env: ?Names = null, net: ?Names = null };
const ScopeLimits = struct { fuel: ?u64 = null, memoryBytes: ?u32 = null };

const ActionJson = struct {
    name: []const u8,
    description: []const u8 = "",
    schema: ?Value = null,
    sync: bool = false,
};
const ToolJson = struct {
    type: []const u8,
    typescript: bool = true,
    lib: Names = &.{},
    image: ?[]const u8 = null,
    /// Locale files by tag, each as base64. A lone entry tagged `*` with empty data names
    /// every locale a native build embeds (`sdk.locales.builtin`). A Wasm build reads it as
    /// a damaged file, so it adds no code to the modules that cannot serve it.
    locales: []const LocaleJson = &.{},
    name: []const u8 = "",
    actions: []const ActionJson = &.{},
    root: []const u8 = "/work",
    backend: bool = false,
    mounts: Names = &.{},
    /// The places of the read-only backends: 0 for `backend`, or a mount's index.
    readOnly: []const u32 = &.{},
    /// The places the core serves as GitHub repositories. Their host only fetches.
    github: []const GitHubJson = &.{},
    /// The places of the live mounts. Their host answers only the worker calls. Each takes
    /// four strings of `liveBindings` (tenant, provider, workspace, incarnation) and its cap
    /// from `liveBytes`, in order. Flat lists reuse the parsers other fields already need.
    live: []const u32 = &.{},
    liveBindings: Names = &.{},
    liveBytes: []const u32 = &.{},
    /// A JavaScript tool's cell limits, which `toolLimits` checks.
    limits: ?Value = null,
    storageBytes: ?u32 = null,
};
const LocaleJson = struct { tag: []const u8, data: Borrowed };

/// A JSON string borrowed from the options text when it holds no escape, as base64 never
/// does, so a locale file's text takes no room in the runtime's arena.
const Borrowed = struct {
    text: []const u8,

    pub fn jsonParse(allocator: Allocator, source: anytype, options: std.json.ParseOptions) !Borrowed {
        const limit = options.max_value_len orelse std.json.Scanner.default_max_value_len;
        return switch (try source.nextAllocMax(allocator, .alloc_if_needed, limit)) {
            .string, .allocated_string => |text| .{ .text = text },
            else => error.UnexpectedToken,
        };
    }
};
const GitHubJson = struct {
    place: u32,
    owner: []const u8,
    repo: []const u8,
    ref: []const u8 = "HEAD",
    token: ?[]const u8 = null,
    preload: []const []const u8 = &.{},
    history: u32 = 0,
};
const CreateJson = struct {
    tools: []const ToolJson = &.{},
    // A file holds base64 `data`, or the `slot` of the host's binary files.
    files: []const struct { path: []const u8, data: []const u8 = "", slot: ?u32 = null } = &.{},
    cwd: ?[]const u8 = null,
    permissions: ?Value = null,
    limits: ?Value = null,
    env: []const Runtime.Variable = &.{},
    id: ?[]const u8 = null,
    lite: bool = false,
    restore: bool = false,
};

/// Decodes a base64 byte string into `arena`.
pub fn decode(arena: Allocator, text: []const u8) error{ InvalidJson, OutOfMemory }![]u8 {
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(text) catch return error.InvalidJson;
    const data = try arena.alloc(u8, size);
    decoder.decode(data, text) catch return error.InvalidJson;
    return data;
}

/// Read a runtime's or a view's grants. A key other than read, write, env and net, or a list
/// that is not of strings, is an option the runtime does not support.
fn permissions(
    arena: Allocator,
    value: ?Value,
) error{ Unsupported, OutOfMemory }!?Runtime.Permissions {
    const item = value orelse return null;
    if (item == .null) return null;
    const p = std.json.parseFromValueLeaky(Permissions, arena, item, strict_options) catch |err|
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Unsupported,
        };
    assert(item == .object);
    return .{ .read = p.read, .write = p.write, .env = p.env, .net = p.net };
}

/// Read a run's, a view's or a runtime's limits. An unknown key is an option the runtime does
/// not support, and a value that is not a whole number in range is a limit it refuses. The
/// SDK then checks each limit against its parent's.
fn scopeLimits(value: ?Value) error{ Unsupported, Limit }!ScopeLimits {
    const item = value orelse return .{};
    if (item == .null) return .{};
    if (item != .object) return error.Unsupported;
    var limits: ScopeLimits = .{};
    var it = item.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, "fuel")) {
            limits.fuel = wholeNumber(entry.value_ptr.*, std.math.maxInt(u64)) orelse return error.Limit;
        } else if (std.mem.eql(u8, key, "memoryBytes")) {
            const amount = wholeNumber(entry.value_ptr.*, std.math.maxInt(u32)) orelse return error.Limit;
            limits.memoryBytes = @intCast(amount);
        } else return error.Unsupported;
    }
    assert(limits.memoryBytes == null or limits.memoryBytes.? <= std.math.maxInt(u32));
    return limits;
}

/// A JSON number that is a whole number from 0 to `max`, or null for any other value. A host
/// may write a whole number as a float, as Swift's encoder of doubles does.
fn wholeNumber(value: Value, max: u64) ?u64 {
    assert(max >= std.math.maxInt(u32));
    switch (value) {
        .integer => |n| return if (n >= 0 and n <= max) @intCast(n) else null,
        .float => |f| {
            const top: f64 = @floatFromInt(max);
            if (!(f >= 0) or f > top or @trunc(f) != f) return null;
            return @min(max, std.math.lossyCast(u64, f));
        },
        .number_string => |text| {
            const n = std.fmt.parseUnsigned(u64, text, 10) catch return null;
            return if (n <= max) n else null;
        },
        else => return null,
    }
}

/// Refuse a key that `T` does not declare at the top level of `text`, which already parsed.
/// The scan skips each value, so a large list of files costs no second parse.
fn knownKeys(
    comptime T: type,
    arena: Allocator,
    text: []const u8,
) error{ Unsupported, InvalidJson, OutOfMemory }!void {
    var scanner = std.json.Scanner.initCompleteInput(arena, text);
    defer scanner.deinit();
    const open = scanner.next() catch return error.InvalidJson;
    if (open != .object_begin) return error.InvalidJson;
    while (true) {
        const token = scanner.nextAlloc(arena, .alloc_if_needed) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidJson,
        };
        const key = switch (token) {
            .object_end => return,
            .string, .allocated_string => |name| name,
            else => return error.InvalidJson,
        };
        const known = inline for (comptime std.meta.fieldNames(T)) |declared| {
            if (std.mem.eql(u8, declared, key)) break true;
        } else false;
        if (!known) return error.Unsupported;
        scanner.skipValue() catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidJson,
        };
    }
}

/// Parse `zembed_runtime_create` options into the Zig SDK's `Create`. Locale files decode
/// into `scratch`, which the caller may free once the runtime copied them.
pub fn parseCreate(arena: Allocator, scratch: Allocator, text: []const u8, hooks: Hooks) !Created {
    const json = std.json.parseFromSliceLeaky(CreateJson, arena, text, parse_options) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
    // Nested tools keep keys an older core ignores, so only the top level refuses one.
    try knownKeys(CreateJson, arena, text);
    const limits = try scopeLimits(json.limits);
    // A full runtime without a JavaScript tool gets the default one, which needs the event hook.
    const implied = !json.lite and for (json.tools) |item| {
        if (std.mem.eql(u8, item.type, "javascript")) break false;
    } else true;
    const tools = try arena.alloc(Runtime.Tool, json.tools.len + @intFromBool(implied));
    for (json.tools, tools[0..json.tools.len]) |item, *tool| tool.* = try parseTool(arena, scratch, item, hooks);
    if (implied) tools[json.tools.len] = try parseTool(arena, scratch, .{ .type = "javascript" }, hooks);
    const files = try arena.alloc(Runtime.Seed, json.files.len);
    for (json.files, files) |item, *seed| seed.* = .{
        .path = item.path,
        .data = if (item.slot) |slot| data: {
            // A slot names the host's bytes in place, so a file never carries both forms.
            if (item.data.len != 0 or slot >= hooks.slots.len) return error.InvalidJson;
            break :data hooks.slots[slot];
        } else try decode(arena, item.data),
    };
    assert(tools.len >= json.tools.len);
    return .{ .lite = json.lite, .restore = json.restore, .create = .{
        .id = json.id,
        .tools = tools,
        .files = files,
        .cwd = json.cwd,
        .permissions = try permissions(arena, json.permissions),
        .limits = .{ .fuel = limits.fuel, .memory_bytes = limits.memoryBytes },
        .env = json.env,
    } };
}

// A schema arrives as a JSON value, or as JSON text that keeps its key order in any host.
fn schemaText(arena: Allocator, value: ?Value) !?[]const u8 {
    const schema = value orelse return null;
    if (schema == .string) return schema.string;
    return try std.json.Stringify.valueAlloc(arena, schema, .{});
}

// A read-only backend has no change calls, so the runtime mounts an overlay over it.
fn served(
    serve: *const fn (*anyopaque, u32) BackendError!Runtime.Filesystem.Backend,
    owner: *anyopaque,
    place: u32,
    read_only: []const u32,
) BackendError!Runtime.Filesystem.Backend {
    var backend = try serve(owner, place);
    if (std.mem.findScalar(u32, read_only, place) == null) return backend;
    backend.write = null;
    backend.mkdir = null;
    backend.remove = null;
    backend.rename = null;
    return backend;
}

// The backend at `place`: a GitHub repository the core serves, or the host's own storage.
fn mounted(
    serve: *const fn (*anyopaque, u32) BackendError!Runtime.Filesystem.Backend,
    hooks: Hooks,
    item: ToolJson,
    place: u32,
) BackendError!Runtime.Filesystem.Backend {
    for (item.github) |repo| if (repo.place == place) {
        const github = hooks.github orelse return error.Unsupported;
        return github(hooks.owner, place, .{
            .owner = repo.owner,
            .repo = repo.repo,
            .ref = repo.ref,
            .token = repo.token,
            .preload = repo.preload,
            .history = repo.history,
        });
    };
    return served(serve, hooks.owner, place, item.readOnly);
}

/// The tag of the lone `locales` entry that names every built-in locale.
const builtin_tag = "*";

/// Whether a native tool names the built-in locales: one entry, tagged `*`, with no data.
fn namesBuiltin(item: ToolJson) bool {
    comptime assert(!is_wasm);
    if (item.locales.len != 1) return false;
    assert(builtin_tag.len == 1);
    return std.mem.eql(u8, item.locales[0].tag, builtin_tag) and item.locales[0].data.text.len == 0;
}

fn parseTool(arena: Allocator, scratch: Allocator, item: ToolJson, hooks: Hooks) !Runtime.Tool {
    const eql = std.mem.eql;
    if (eql(u8, item.type, "javascript")) {
        const lib = try arena.alloc(Runtime.Library, item.lib.len);
        for (item.lib, lib) |name, *entry| entry.* = std.meta.stringToEnum(Runtime.Library, name) orelse
            return error.Unsupported;
        const locales = try arena.alloc(Runtime.Locale, item.locales.len);
        for (item.locales, locales) |entry, *locale| locale.* = .{
            .tag = entry.tag,
            .bytes = decode(scratch, entry.data.text) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidJson => return error.InvalidLocale,
            },
        };
        const limits = try toolLimits(item.limits);
        return sdk.javascript(.{
            .typescript = item.typescript,
            .lib = lib,
            .image = if (item.image) |data| try decode(arena, data) else null,
            .locales = if (!is_wasm and namesBuiltin(item)) sdk.locales.builtin else locales,
            .limits = .{
                .memory_bytes = limits.memoryBytes,
                .max_checks = limits.maxChecks,
                .slice = limits.slice,
            },
            .storage_bytes = item.storageBytes,
            .context = hooks.owner,
            .on_event = hooks.on_event,
        });
    }
    if (eql(u8, item.type, "fs")) {
        const serve = hooks.backend orelse if (item.backend or item.mounts.len != 0)
            return error.Unsupported
        else
            return sdk.fs(.{ .root = item.root });
        const places: u32 = if (item.backend) 1 else @intCast(item.mounts.len);
        for (item.github) |repo| {
            if (repo.place >= places) return error.Unsupported;
            if (repo.owner.len == 0 or repo.repo.len == 0 or repo.ref.len == 0) return error.Unsupported;
            if (repo.history > sdk.github.max_history) return error.Unsupported;
        }
        if (item.liveBindings.len != item.live.len * 4 or item.liveBytes.len != item.live.len)
            return error.Unsupported;
        for (item.live) |place| if (item.backend or place >= places) return error.Unsupported;
        const mounts = try arena.alloc(Runtime.Filesystem.Mount, item.mounts.len);
        for (item.mounts, mounts, 0..) |path, *entry, i| entry.* = for (item.live, 0..) |place, n| {
            if (place != i) continue;
            const worker = hooks.worker orelse return error.Unsupported;
            // Four empty parts name a mount without a binding.
            const parts = item.liveBindings[n * 4 ..][0..4];
            const bound = parts[0].len + parts[1].len + parts[2].len + parts[3].len != 0;
            break .{ .path = path, .live = .{
                .binding = if (bound) .{ .tenant = parts[0], .provider = parts[1], .workspace = parts[2], .incarnation = parts[3] } else null,
                .max_bytes = item.liveBytes[n],
                .worker = try worker(hooks.owner, @intCast(i)),
            } };
        } else .{ .path = path, .backend = try mounted(serve, hooks, item, @intCast(i)) };
        return sdk.fs(.{
            .root = item.root,
            .backend = if (item.backend) try mounted(serve, hooks, item, 0) else null,
            .mounts = mounts,
        });
    }
    if (eql(u8, item.type, "sh")) return sdk.sh();
    if (eql(u8, item.type, "py")) return sdk.python();
    if (eql(u8, item.type, "network")) return sdk.network(.{ .send = hooks.send });
    if (eql(u8, item.type, "search")) return sdk.search();
    if (!eql(u8, item.type, "tool")) return error.Unsupported;
    // The core marks a whole tool synchronous, so its actions agree or the tool fails.
    const sync = item.actions.len != 0 and item.actions[0].sync;
    const actions = try arena.alloc(Runtime.Action, item.actions.len);
    for (item.actions, actions) |spec, *action| {
        if (spec.sync != sync) return error.Unsupported;
        const owner = try arena.create(Action);
        owner.* = .{ .owner = hooks.owner, .qualified = try arena.print("{s}.{s}", .{ item.name, spec.name }) };
        action.* = .{
            .name = spec.name,
            .description = spec.description,
            .schema = try schemaText(arena, spec.schema),
            .context = owner,
            .run = hooks.run,
        };
    }
    return sdk.tool(.{ .name = item.name, .actions = actions, .sync = sync });
}

/// A JavaScript tool's limits: a cell's, with a heap of at least 1 MiB. The tool refuses any
/// other key or value as its policy.
fn toolLimits(value: ?Value) error{InvalidPolicy}!CellLimits {
    const limits = cellLimits(value, true) catch return error.InvalidPolicy;
    if (limits.memoryBytes) |n| if (n < 1 << 20) return error.InvalidPolicy;
    assert(limits.memoryBytes == null or limits.memoryBytes.? <= std.math.maxInt(u32));
    return limits;
}

const ScopeJson = struct {
    cwd: ?[]const u8 = null,
    permissions: ?Value = null,
    tools: ?Names = null,
    limits: ?Value = null,
};

/// Parse `zembed_runtime_scope` options. An unknown key or a value of the wrong type is an
/// option the view does not support.
pub fn parseScope(arena: Allocator, text: []const u8) !Runtime.Scope {
    const json = try parseStrict(ScopeJson, arena, text);
    const limits = try scopeLimits(json.limits);
    return .{
        .cwd = json.cwd,
        .permissions = try permissions(arena, json.permissions),
        .tools = json.tools,
        .limits = .{ .fuel = limits.fuel, .memory_bytes = limits.memoryBytes },
    };
}

const strict_options: std.json.ParseOptions = .{
    .allocate = .alloc_always,
    .ignore_unknown_fields = false,
};

/// Parse a run's or a view's options. An unknown key or a value of the wrong type is
/// unsupported, and only text that is not JSON reads as such.
fn parseStrict(
    comptime T: type,
    arena: Allocator,
    text: []const u8,
) error{ InvalidJson, Unsupported, OutOfMemory }!T {
    if (text.len == 0) return .{};
    return std.json.parseFromSliceLeaky(T, arena, text, strict_options) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.SyntaxError, error.UnexpectedEndOfInput => error.InvalidJson,
        else => error.Unsupported,
    };
}

/// Byte handles cross as base64 strings by name.
fn handles(arena: Allocator, value: ?Value) ![]const sdk.Bytes {
    const object = (value orelse return &.{});
    if (object != .object) return error.InvalidJson;
    const result = try arena.alloc(sdk.Bytes, object.object.count());
    var it = object.object.iterator();
    for (result) |*entry| {
        const item = it.next().?;
        if (item.value_ptr.* != .string) return error.InvalidJson;
        entry.* = .{ .name = item.key_ptr.*, .data = try decode(arena, item.value_ptr.string) };
    }
    assert(it.next() == null);
    return result;
}

fn context(arena: Allocator, value: ?Value) !?[]const u8 {
    const item = value orelse return null;
    return try std.json.Stringify.valueAlloc(arena, item, .{});
}

const ExecJson = struct {
    id: ?[]const u8 = null,
    context: ?Value = null,
    bytes: ?Value = null,
    tools: ?Names = null,
    limits: ?Value = null,
};

/// Parse `zembed_runtime_exec` options, as strictly as a view's. The exporter sets the event
/// hook.
pub fn parseExec(arena: Allocator, text: []const u8) !Runtime.Exec {
    const json = try parseStrict(ExecJson, arena, text);
    const limits = try scopeLimits(json.limits);
    return .{
        .id = json.id,
        .context = try context(arena, json.context),
        .bytes = try handles(arena, json.bytes),
        .tools = json.tools,
        .limits = .{ .fuel = limits.fuel, .memory_bytes = limits.memoryBytes },
    };
}

const CellLimits = struct { memoryBytes: ?u64 = null, maxChecks: ?u64 = null, slice: ?u64 = null };

/// Parse a cell's options. An unknown key or a value of the wrong type is a policy the cell
/// cannot apply, so every SDK refuses it alike. Only text that is not JSON reads as such.
fn parseCell(
    comptime T: type,
    arena: Allocator,
    text: []const u8,
) error{ InvalidJson, InvalidPolicy, OutOfMemory }!T {
    if (text.len == 0) return .{};
    return std.json.parseFromSliceLeaky(T, arena, text, strict_options) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.SyntaxError, error.UnexpectedEndOfInput => error.InvalidJson,
        else => error.InvalidPolicy,
    };
}

/// Read a cell's limits. An unknown key is an invalid policy, and a value that is not an
/// integer from 0 to 2^32 - 1 is an invalid limit. A turn keeps its session's heap, so it
/// passes `heap` false and refuses `memoryBytes`.
fn cellLimits(value: ?Value, heap: bool) error{ InvalidPolicy, InvalidLimit }!CellLimits {
    const item = value orelse return .{};
    if (item != .object) return error.InvalidPolicy;
    var limits: CellLimits = .{};
    var it = item.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const slot = if (heap and std.mem.eql(u8, key, "memoryBytes"))
            &limits.memoryBytes
        else if (std.mem.eql(u8, key, "maxChecks"))
            &limits.maxChecks
        else if (std.mem.eql(u8, key, "slice"))
            &limits.slice
        else
            return error.InvalidPolicy;
        slot.* = try cellLimit(entry.value_ptr.*);
    }
    assert(heap or limits.memoryBytes == null);
    return limits;
}

fn cellLimit(value: Value) error{InvalidLimit}!u64 {
    const amount = wholeNumber(value, std.math.maxInt(u32)) orelse return error.InvalidLimit;
    assert(amount <= std.math.maxInt(u32));
    return amount;
}

/// Both start and restore accept exactly these language names on the wire.
pub const Language = enum { js, sh, py };
/// A JSON value kept as its text, so a spawn passes it on without decoding and writing it again.
const Raw = struct {
    text: []const u8,

    pub fn jsonParse(arena: Allocator, source: anytype, options: std.json.ParseOptions) !Raw {
        _ = options;
        const start = source.cursor;
        try source.skipValue();
        var text = std.mem.trim(u8, source.input[start..source.cursor], " \t\r\n");
        assert(text.len != 0);
        // A number ends at its delimiter, which the scanner may already have read.
        if (text[0] != '{' and text[0] != '[' and text[0] != '"')
            text = std.mem.trimEnd(u8, text, ",}] \t\r\n");
        return .{ .text = try arena.dupe(u8, text) };
    }
};

const SpawnJson = struct {
    language: []const u8 = "js",
    stdin: ?[]const u8 = null,
    argv: ?[]const []const u8 = null,
    hostCommands: ?[]const []const u8 = null,
    allTools: ?Raw = null,
    context: ?Raw = null,
    bytes: ?Value = null,
    deterministic: ?struct { seed: u64, startedAt: f64 } = null,
    typescript: ?bool = null,
    limits: ?Value = null,
    stored: ?Value = null,
    storageBytes: ?u32 = null,
    timers: ?[]const u8 = null,
    answers: []const Value = &.{},
    id: ?[]const u8 = null,
};

/// Initial `load` values cross as one JSON object, kept in its key order.
fn storedValues(arena: Allocator, value: ?Value) ![]const sdk.Stored {
    const object = value orelse return &.{};
    if (object != .object) return error.InvalidJson;
    const result = try arena.alloc(sdk.Stored, object.object.count());
    var it = object.object.iterator();
    for (result) |*entry| {
        const item = it.next().?;
        entry.* = .{ .key = item.key_ptr.*, .value = try std.json.Stringify.valueAlloc(arena, item.value_ptr.*, .{}) };
    }
    assert(it.next() == null);
    return result;
}

/// Start a manual cell with the selected interpreter and the common answer journal.
pub fn spawn(box: *sdk.Runtime, arena: Allocator, source: []const u8, text: []const u8, previous: ?*sdk.Cell) !sdk.Cell {
    // The previous cell goes whether or not the new one takes its memory. `js.spawn` owns it
    // from its call, so only the paths before that free it here.
    var spare = previous;
    errdefer if (spare) |old| old.deinit();
    const json = try parseCell(SpawnJson, arena, text);
    const answers = try arena.alloc(sdk.Cell.Answered, json.answers.len);
    for (json.answers, answers) |item, *answer| answer.* = try parseAnswer(arena, item);
    const seed: ?sdk.Deterministic = if (json.deterministic) |d|
        .{ .seed = d.seed, .started_at = d.startedAt }
    else
        null;
    const language = std.meta.stringToEnum(Language, json.language) orelse return error.Unsupported;
    if (language != .js) {
        if (spare) |old| old.deinit();
        spare = null;
        if (json.allTools != null or json.context != null or json.bytes != null or
            json.typescript != null or json.limits != null or json.stored != null or
            json.storageBytes != null or json.timers != null) return error.Unsupported;
        const options: sdk.ScriptOptions = .{
            .deterministic = seed,
            .answers = answers,
            .stdin = json.stdin orelse "",
            .argv = json.argv orelse &.{},
            .host_commands = json.hostCommands orelse &.{},
            .id = json.id,
        };
        if (language == .sh) return box.sh.spawn(source, options);
        return box.py.spawn(source, options);
    }
    if (json.stdin != null or json.argv != null or json.hostCommands != null) return error.Unsupported;
    const limits = try cellLimits(json.limits, true);
    const all_tools = if (json.allTools) |raw| raw.text else "[]";
    const cell_context = if (json.context) |raw| raw.text else null;
    const bytes = try handles(arena, json.bytes);
    const stored = try storedValues(arena, json.stored);
    spare = null;
    return box.js.spawn(source, .{
        .all_tools = all_tools,
        .context = cell_context,
        .bytes = bytes,
        .deterministic = seed,
        .typescript = json.typescript,
        .limits = .{
            .memory_bytes = limits.memoryBytes,
            .max_checks = limits.maxChecks,
            .slice = limits.slice,
        },
        .stored = stored,
        .storage_bytes = json.storageBytes,
        .timers = if (std.mem.eql(u8, json.timers orelse "auto", "manual")) .manual else .auto,
        .answers = answers,
        .id = json.id,
        .previous = previous,
    });
}

fn field(object: std.json.ObjectMap, key: []const u8) !Value {
    return object.get(key) orelse error.InvalidJson;
}

fn number(value: Value) !f64 {
    return switch (value) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        else => error.InvalidJson,
    };
}

// The TypeScript form of an answer, which `writeAnswers` writes.
fn parseAnswer(arena: Allocator, item: Value) !sdk.Cell.Answered {
    if (item != .object) return error.InvalidJson;
    const object = item.object;
    const call = try field(object, "call");
    if (call != .object) return error.InvalidJson;
    const kind = try field(call.object, "type");
    if (kind != .string) return error.InvalidJson;
    if (std.mem.eql(u8, kind.string, "clock")) return .{ .clock = try readings(arena, try field(object, "value")) };
    const id = try field(call.object, "id");
    if (id != .integer) return error.InvalidJson;
    const key = std.math.cast(u32, id.integer) orelse return error.InvalidJson;
    var answer: sdk.Cell.Answered = .{};
    if (std.mem.eql(u8, kind.string, "timer")) {
        const ms = try field(call.object, "delayMs");
        if (ms != .integer) return error.InvalidJson;
        answer.call = .{
            .id = key,
            .tool = "setTimeout",
            .input = "null",
            .timer_ms = std.math.cast(u32, ms.integer) orelse return error.InvalidJson,
        };
    } else {
        if (!std.mem.eql(u8, kind.string, "tool")) return error.InvalidJson;
        const name = try field(call.object, "name");
        if (name != .string) return error.InvalidJson;
        answer.call = .{
            .id = key,
            .tool = name.string,
            .input = try std.json.Stringify.valueAlloc(arena, try field(call.object, "input"), .{}),
            .omitted = call.object.get("omitted") != null,
        };
    }
    if (object.get("message")) |message| {
        if (message != .string) return error.InvalidJson;
        answer.message = message.string;
    }
    if (object.get("value")) |value| answer.value = try std.json.Stringify.valueAlloc(arena, value, .{});
    if (object.get("now")) |now| answer.now = try number(now);
    if (object.get("sync")) |sync| answer.sync = sync == .bool and sync.bool;
    return answer;
}

// A clock run's readings as `[milliseconds, count]` pairs. The replay rejects a negative reading
// or a zero count as diverged, as it does in the SDKs that take typed answers.
fn readings(arena: Allocator, value: Value) ![]const sdk.Cell.Reading {
    if (value != .array) return error.InvalidJson;
    const run = try arena.alloc(sdk.Cell.Reading, value.array.items.len);
    for (value.array.items, run) |item, *reading| {
        if (item != .array or item.array.items.len != 2) return error.InvalidJson;
        const count = item.array.items[1];
        if (count != .integer or count.integer < 0 or count.integer > std.math.maxInt(u32)) return error.InvalidJson;
        reading.* = .{ .ms = try number(item.array.items[0]), .count = @intCast(count.integer) };
    }
    return run;
}

/// A recovery suffix contains replies to existing calls, never replay inputs or new calls.
pub fn deliveries(arena: Allocator, text: []const u8) ![]const sdk.Cell.Delivery {
    if (text.len == 0) return &.{};
    const list = std.json.parseFromSliceLeaky(Value, arena, text, parse_options) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidJson;
    if (list != .array) return error.InvalidJson;
    const result = try arena.alloc(sdk.Cell.Delivery, list.array.items.len);
    for (list.array.items, result) |item, *entry| {
        if (item != .object) return error.InvalidJson;
        const object = item.object;
        const key = try field(object, "id");
        if (key != .integer) return error.InvalidJson;
        const id = std.math.cast(u32, key.integer) orelse return error.InvalidJson;
        const now = if (object.get("now")) |time| try number(time) else null;
        if (object.count() != 2 + @as(u32, @intFromBool(now != null))) return error.InvalidJson;
        if (object.get("message")) |message| {
            if (message != .string) return error.InvalidJson;
            entry.* = .{ .reject = .{ .id = id, .message = message.string, .now = now } };
        } else {
            const value = try std.json.Stringify.valueAlloc(arena, try field(object, "value"), .{});
            entry.* = .{ .resolve = .{ .id = id, .value = value, .now = now } };
        }
    }
    return result;
}

const RestoreJson = struct { limits: ?Value = null };

/// Parse restore options: the heap size and tighter budgets.
pub fn parseRestore(arena: Allocator, text: []const u8) !sdk.Limits {
    const json = try parseCell(RestoreJson, arena, text);
    const limits = try cellLimits(json.limits, true);
    return .{
        .memory_bytes = limits.memoryBytes,
        .max_checks = limits.maxChecks,
        .slice = limits.slice,
    };
}

const SessionJson = struct {
    allTools: ?Value = null,
    context: ?Value = null,
    bytes: ?Value = null,
    limits: ?Value = null,
    stored: ?Value = null,
    storageBytes: ?u32 = null,
    /// Each driver of a turn fires its timers, so a session accepts this option and ignores it.
    timers: ?[]const u8 = null,
};

/// Parse `zembed_session_create` options.
pub fn parseSession(arena: Allocator, text: []const u8) !sdk.SessionOptions {
    const json = try parseCell(SessionJson, arena, text);
    const limits = try cellLimits(json.limits, true);
    return .{
        .all_tools = try context(arena, json.allTools) orelse "[]",
        .context = try context(arena, json.context),
        .bytes = try handles(arena, json.bytes),
        .limits = .{
            .memory_bytes = limits.memoryBytes,
            .max_checks = limits.maxChecks,
            .slice = limits.slice,
        },
        .stored = try storedValues(arena, json.stored),
        .storage_bytes = json.storageBytes,
    };
}

const TurnJson = struct {
    typescript: ?bool = null,
    tools: ?Names = null,
    limits: ?Value = null,
};

/// Parse a session turn's options. A turn keeps its session's heap.
pub fn parseTurn(arena: Allocator, text: []const u8) !sdk.TurnOptions {
    const json = try parseCell(TurnJson, arena, text);
    const limits = try cellLimits(json.limits, false);
    if (json.tools) |tools| try distinct(tools);
    return .{
        .typescript = json.typescript,
        .tools = json.tools,
        .limits = .{ .max_checks = limits.maxChecks, .slice = limits.slice },
    };
}

/// A turn's tool list names each tool once, and no name is empty.
fn distinct(tools: Names) error{InvalidPolicy}!void {
    for (tools, 0..) |name, i| {
        if (name.len == 0) return error.InvalidPolicy;
        for (tools[0..i]) |earlier| if (std.mem.eql(u8, earlier, name)) return error.InvalidPolicy;
    }
}

/// Parse the reply to one work item. A response's location and body come from `gpa`, which
/// the run frees.
pub fn parseReply(arena: Allocator, gpa: Allocator, text: []const u8) !sdk.WorkReply {
    const json = std.json.parseFromSliceLeaky(Value, arena, text, parse_options) catch return error.InvalidJson;
    if (json != .object) return error.InvalidJson;
    const object = json.object;
    if (object.get("fired") != null) return .fired;
    // The core writes the text of a host's failure, so every SDK reports it alike.
    if (object.get("failed")) |failed| {
        if (failed != .bool or !failed.bool) return error.InvalidJson;
        return .{ .answer = .{ .message = "Tool failed" } };
    }
    if (object.get("unsupported")) |unsupported| {
        if (unsupported != .bool or !unsupported.bool) return error.InvalidJson;
        return .{ .fetched = .{ .message = "Unsupported" } };
    }
    if (object.get("message")) |message| {
        if (message != .string) return error.InvalidJson;
        if (object.get("status") != null) return .{ .fetched = .{ .message = message.string } };
        return .{ .answer = .{ .message = message.string } };
    }
    if (object.get("status")) |code| {
        if (code != .integer or code.integer < 0 or code.integer > 999) return error.InvalidJson;
        const location = if (object.get("location")) |l| (if (l == .string) l.string else "") else "";
        const body = if (object.get("body")) |b| (if (b == .string) b.string else "") else "";
        const decoded = try decode(arena, body);
        const owned_location = try gpa.dupe(u8, location);
        errdefer gpa.free(owned_location);
        return .{ .fetched = .{ .response = .{
            .status = @intCast(code.integer),
            .location = owned_location,
            .body = try gpa.dupe(u8, decoded),
        } } };
    }
    const value = object.get("value") orelse return .{ .answer = .{ .value = "null" } };
    return .{ .answer = .{ .value = try std.json.Stringify.valueAlloc(arena, value, .{}) } };
}

// The cell writes a tool call's operation ID when the call does not carry one.
fn writeCallOf(out: *Io.Writer, call: sdk.Call, cell: ?*const sdk.Cell) Io.Writer.Error!void {
    if (call.timer_ms != null or call.operation_id.len != 0) return writeCall(out, call);
    const owner = cell orelse return writeCall(out, call);
    var buf: [1024]u8 = undefined;
    var id: Io.Writer = .fixed(&buf);
    owner.writeOperation(&id, call.id) catch return error.WriteFailed;
    var named = call;
    named.operation_id = id.buffered();
    return writeCall(out, named);
}

fn writeCall(out: *Io.Writer, call: sdk.Call) Io.Writer.Error!void {
    if (call.timer_ms) |delay| return out.print("{{\"type\":\"timer\",\"id\":{d},\"delayMs\":{d}}}", .{ call.id, delay });
    try out.print("{{\"type\":\"tool\",\"id\":{d},\"name\":{f},\"input\":{s}", .{
        call.id,
        std.json.fmt(call.tool, .{}),
        call.input,
    });
    if (call.omitted) try out.writeAll(",\"omitted\":true");
    if (call.operation_id.len != 0)
        try out.print(",\"operationId\":{f}", .{std.json.fmt(call.operation_id, .{})});
    try out.writeByte('}');
}

/// Write one event in the TypeScript SDK's `CellEvent` shape.
pub fn writeEvent(out: *Io.Writer, event: sdk.Event) Io.Writer.Error!void {
    switch (event) {
        .call => |call| try writeCall(out, call),
        .output => |item| switch (item) {
            .text => |text| try out.print("{{\"type\":\"text\",\"text\":{f}}}", .{std.json.fmt(text, .{})}),
            .image => |image| try out.print("{{\"type\":\"image\",\"dataUrl\":{f},\"detail\":{f}}}", .{
                std.json.fmt(image.data_url, .{}),
                std.json.fmt(image.detail, .{}),
            }),
            .audio => |audio| try out.print("{{\"type\":\"audio\",\"dataUrl\":{f}}}", .{std.json.fmt(audio.data_url, .{})}),
        },
        .store => |entry| try out.print("{{\"type\":\"store\",\"key\":{f},\"value\":{s}}}", .{
            std.json.fmt(entry.key, .{}),
            entry.value,
        }),
        .cleared => |id| try out.print("{{\"type\":\"timer-cleared\",\"id\":{d}}}", .{id}),
        .message => |message| try out.print("{{\"type\":\"message\",\"name\":{f},\"data\":{s}}}", .{
            std.json.fmt(message.name, .{}),
            if (message.data.len == 0) "null" else message.data,
        }),
        .log => |line| try out.print("{{\"type\":\"log\",\"level\":\"{t}\",\"text\":{f}}}", .{
            line.level,
            std.json.fmt(line.text, .{}),
        }),
        .notice => |text| try out.print("{{\"type\":\"notice\",\"text\":{f}}}", .{std.json.fmt(text, .{})}),
        .yield => try out.writeAll("{\"type\":\"yield\"}"),
    }
}

/// Write a cell's state in the TypeScript SDK's `State` shape.
/// `whole` states that `out` keeps every byte it wrote in its buffer, as an allocating writer
/// does, so events that repeat the pending calls copy their bytes.
pub fn writeState(
    out: *Io.Writer,
    state: sdk.State,
    cell: ?*const sdk.Cell,
    removed: ?[]const u32,
    whole: bool,
) Io.Writer.Error!void {
    try out.print("{{\"status\":\"{t}\",", .{state.status});
    if (removed) |slots| {
        try out.writeAll("\"removed\":[");
        for (slots, 0..) |slot, i| {
            if (i != 0) try out.writeByte(',');
            try out.print("{d}", .{slot});
        }
        try out.writeAll("],");
    }
    try out.writeAll("\"pending\":[");
    const start = out.end;
    for (state.pending, 0..) |call, i| {
        if (i != 0) try out.writeByte(',');
        try writeCallOf(out, call, cell);
    }
    const end = out.end;
    try out.writeAll("],\"events\":[");
    if (whole and state.pending.len != 0 and repeatsPending(state)) {
        // The events write the same calls, so they take the pending list's bytes.
        assert(end > start);
        const copy = try out.writableSlice(end - start);
        @memcpy(copy, out.buffer[start..end]);
    } else for (state.events, 0..) |event, i| {
        if (i != 0) try out.writeByte(',');
        if (event == .call) try writeCallOf(out, event.call, cell) else try writeEvent(out, event);
    }
    try out.writeByte(']');
    if (state.value) |value| try out.print(",\"value\":{s}", .{value});
    if (state.@"error") |failure| {
        try out.print(",\"error\":{{\"message\":{f}", .{std.json.fmt(failure.message, .{})});
        if (failure.stack) |stack| try out.print(",\"stack\":{f}", .{std.json.fmt(stack, .{})});
        try out.writeByte('}');
    }
    if (state.limit) |limit| try out.print(",\"limit\":\"{s}\"", .{switch (limit) {
        .memory_bytes => "memoryBytes",
        .output_bytes => "outputBytes",
        .fuel, .operations => @tagName(limit),
    }});
    try out.writeByte('}');
}

/// Whether the events are exactly the pending calls, field for field and in order.
fn repeatsPending(state: sdk.State) bool {
    if (state.events.len != state.pending.len) return false;
    for (state.events, state.pending) |event, call| {
        if (event != .call) return false;
        const made = event.call;
        if (made.id != call.id or made.omitted != call.omitted) return false;
        if (made.timer_ms != call.timer_ms) return false;
        if (!std.mem.eql(u8, made.tool, call.tool)) return false;
        if (!std.mem.eql(u8, made.input, call.input)) return false;
        if (!std.mem.eql(u8, made.operation_id, call.operation_id)) return false;
    }
    return true;
}

/// Write answers in the TypeScript SDK's `Answer` shape, which `parseSpawn` reads back.
pub fn writeAnswers(out: *Io.Writer, answers: []const sdk.Cell.Answered) Io.Writer.Error!void {
    try out.writeByte('[');
    for (answers, 0..) |answer, i| {
        if (i != 0) try out.writeByte(',');
        if (answer.clock.len != 0) {
            try out.writeAll("{\"call\":{\"type\":\"clock\"},\"value\":[");
            for (answer.clock, 0..) |reading, at| {
                if (at != 0) try out.writeByte(',');
                try out.print("[{d},{d}]", .{ reading.ms, reading.count });
            }
            try out.writeAll("]}");
            continue;
        }
        try out.writeAll("{\"call\":");
        try writeCall(out, answer.call);
        if (answer.message) |message| {
            try out.print(",\"message\":{f}", .{std.json.fmt(message, .{})});
        } else try out.print(",\"value\":{s}", .{answer.value});
        if (answer.now) |now| try out.print(",\"now\":{d}", .{now});
        if (answer.sync) try out.writeAll(",\"sync\":true");
        try out.writeByte('}');
    }
    try out.writeByte(']');
}
