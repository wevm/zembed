//! Adapter for the cooperative kernel. Jobs inherit no file or environment snapshots.
//! Cat streams chunks. Other filters consume one bounded input before emitting their result.
const std = @import("std");
const kernel = @import("kernel");
const utils = @import("utils");
const inspect = @import("inspect.zig");
const process = @import("process.zig");

const Bytes = []const u8;

// Direct jobs supply finite input and no host environment or metadata.
pub const names = [_]Bytes{
    "awk",  "basename", "cat",   "column",  "cut",    "dirname", "echo",   "egrep",    "expand",
    "expr", "false",    "fgrep", "fmt",     "fold",   "gawk",    "grep",   "head",     "jq",
    "mawk", "nawk",     "nl",    "paste",   "printf", "rev",     "rg",     "sed",      "seq",
    "sort", "sponge",   "tac",   "tail",    "tee",    "tr",      "true",   "unexpand", "uniq",
    "wc",   "gtimeout", "sleep", "timeout", "xargs",  "yes",     "factor", "numfmt",   "tsort",
} ++ utils.binary_names ++ inspect.names ++ utils.archive_names ++ [_]Bytes{
    "cp", "date", "env", "envsubst", "mv", "printenv", "realpath", "rm", "split", "touch", "truncate",
};

pub fn supports(name: Bytes) bool {
    for (names) |key| if (eq(name, key)) return true;
    return false;
}

pub fn admit(name: Bytes, args: []const Bytes) bool {
    for (inspect.names) |key| if (eq(name, key)) return inspect.admit(name, args);
    for (utils.archive_names) |key| if (eq(name, key)) return utils.archiveInput(name, args) != null;
    if (!supports(name) or !utils.supportsOptions(name, args)) return false;
    if (eq(name, "cat")) return args.len == 0 or (args.len == 1 and args[0].len != 0);
    if (eq(name, "date")) return args.len >= 3;
    if (eq(name, "rm")) return args.len == 2 and eq(args[0], "-f");
    if (eq(name, "split")) return args.len >= 2 and args.len <= 3 and eq(args[0], "-n");
    if (eq(name, "truncate")) return args.len == 3 and eq(args[1], "0");
    if (eq(name, "touch")) return args.len == 1;
    if (sink(name)) {
        const append = args.len > 0 and eq(args[0], "-a");
        return args.len == 1 + @as(u32, @intFromBool(append));
    }
    return true;
}

/// The registry owns the name for the life of the job.
pub fn program(name: Bytes) kernel.Program {
    const timed = eq(name, "sleep") or eq(name, "timeout") or eq(name, "gtimeout");
    if (timed or eq(name, "xargs") or eq(name, "yes")) return .{
        .name = name,
        .run = process.poll,
        .admit = process.admit,
        .authorize = authorize,
        .portable = !timed,
    };
    var result: kernel.Program = .{ .name = name, .run = poll, .admit = admit, .portable = true };
    if (eq(name, "cat")) result.no_args_state_bytes = @sizeOf(Cat);
    return result;
}

fn authorize(
    stage: kernel.Stage,
    registry: []const kernel.Program,
    timer: ?*const kernel.Timer,
    root: bool,
) kernel.Error!void {
    return process.authorize(stage, registry, timer, root, poll);
}

const State = extern struct {
    output: utils.Stream,
    input: [16384]u8,
    diagnostic: [1024]u8,
    scratch: [31712]u8,
    size: u32,
    errors: u32,
    stage: u8,
    status: u8,
};

comptime {
    std.debug.assert(@sizeOf(State) <= 65536);
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn reads(name: []const u8) bool {
    const sources = [_][]const u8{
        "echo", "printf",   "true", "false", "env", "printenv", "basename", "dirname", "seq", "expr",
        "date", "realpath",
    };
    for (sources) |source| if (eq(name, source)) return false;
    return true;
}

fn compute(ctx: *kernel.Context, state: *State, env: []const utils.Entry) kernel.Action {
    if (state.size > state.input.len) return .fail;
    ctx.used = 1 + @as(u64, state.size);
    for (ctx.args) |arg| ctx.used += arg.len;
    if (ctx.used > ctx.allowance) return .fail;
    // Scratch can contain local pointers. No pointer may survive a yield.
    defer @memset(&state.scratch, 0);
    const archive = utils.archiveInput(ctx.name, ctx.args);
    const operand = state.stage == 3 and archive == null;
    const input = state.input[0..state.size];
    const options: utils.Options = .{
        .args = if (operand) ctx.args[0 .. ctx.args.len - 1] else ctx.args,
        .env = env,
        .input_name = if (operand) ctx.args[ctx.args.len - 1] else null,
        .files = if (archive) |key| &.{.{ .name = key, .value = input }} else &.{},
        .stdin = input,
        .stdout = &state.output.bytes,
        .stderr = &state.diagnostic,
        .scratch = &state.scratch,
    };
    const compressed = eq(ctx.name, "gzip") or eq(ctx.name, "gunzip") or eq(ctx.name, "zcat") or
        eq(ctx.name, "tar") or eq(ctx.name, "unzip");
    const call = if (compressed) inflate(ctx.name, options) else utils.run(ctx.name, options);
    const result = call catch |failure| return switch (failure) {
        error.Unsupported => .{ .exit = 2 },
        error.Missing => .{ .exit = 127 },
        error.Denied => .fail,
        error.Limit => .{ .exit = 125 },
    };
    state.output.total = @intCast(result.stdout.len);
    state.errors = @intCast(result.stderr.len);
    state.status = result.status;
    state.stage = 1;
    return emit(state);
}

// The decompression window exceeds the slot's scratch. Borrow one per driver call,
// never per suspended job. Keep this frame off the stack of unrelated filters.
noinline fn inflate(name: Bytes, options: utils.Options) utils.Error!utils.Result {
    // A compressed tar also needs a bounded destination for its headers and member bodies.
    var window: [std.compress.flate.max_window_len + 16384]u8 = undefined;
    var call = options;
    call.scratch = &window;
    return utils.run(name, call);
}

fn emit(state: *State) kernel.Action {
    const bytes = state.output.pending() catch return .fail;
    if (bytes.len != 0) return .{ .stdout = bytes };
    if (state.errors > state.diagnostic.len) return .fail;
    if (state.errors == 0) return .{ .exit = state.status };
    state.stage = 2;
    return .{ .stderr = state.diagnostic[0..state.errors] };
}

/// Offers borrow the kernel's process image until the next poll of this stage.
pub fn poll(ctx: *kernel.Context) kernel.Action {
    return pollWithEnv(ctx, &.{});
}

fn sink(name: []const u8) bool {
    return eq(name, "tee") or eq(name, "sponge");
}

fn inputFile(name: Bytes, args: []const Bytes) ?Bytes {
    if (eq(name, "cp")) return args[0];
    if (eq(name, "cat") and args.len == 1) return args[0];
    if (eq(name, "split") and args.len == 3) return args[2];
    return utils.archiveInput(name, args) orelse utils.inputFile(name, args);
}

fn start(ctx: *kernel.Context, state: *State, env: []const utils.Entry) kernel.Action {
    const args = ctx.args;
    if (!admit(ctx.name, args)) return .{ .exit = 2 };
    if (eq(ctx.name, "mv") or eq(ctx.name, "rm")) {
        state.stage = 4;
        if (eq(ctx.name, "rm")) return .{ .file = .{ .kind = .rm, .id = 1, .path = args[1] } };
        return .{ .file = .{ .kind = .rename, .id = 1, .path = args[0], .data = args[1] } };
    }
    if (eq(ctx.name, "touch") or eq(ctx.name, "truncate")) {
        // Both the private volume and kernel scratch create missing files on empty append.
        state.stage = 4;
        return .{ .file = .{
            .kind = if (eq(ctx.name, "touch")) .append else .write,
            .id = 1,
            .path = args[args.len - 1],
        } };
    }
    if (inputFile(ctx.name, args)) |path| {
        if (!eq(path, "-")) {
            state.stage = 3;
            return .{ .file = .{ .kind = .read, .id = 1, .path = path } };
        }
    }
    if (!reads(ctx.name)) return compute(ctx, state, env);
    return .{ .read = state.input.len };
}

fn finish(ctx: *kernel.Context, state: *State, env: []const utils.Entry) kernel.Action {
    if (eq(ctx.name, "cat")) return .{ .exit = 0 };
    if (state.size > state.input.len) return .fail;
    if (sink(ctx.name) and ctx.args.len != 0) {
        const append = eq(ctx.args[0], "-a");
        if (ctx.args.len > @intFromBool(append)) {
            state.stage = 4;
            return .{ .file = .{
                .id = 1,
                .kind = if (append) .append else .write,
                .path = ctx.args[ctx.args.len - 1],
                .data = state.input[0..state.size],
            } };
        }
    }
    return compute(ctx, state, env);
}

/// The host supplies the effective environment at use. The continuation retains no grants.
pub fn pollWithEnv(ctx: *kernel.Context, env: []const utils.Entry) kernel.Action {
    if (ctx.args.len == 0 and eq(ctx.name, "cat")) return streamCat(ctx);
    for (inspect.names) |key| if (eq(ctx.name, key)) return inspect.poll(ctx);
    return pollUtility(ctx, env, false);
}

// The kernel retains the last read across short writes. Zero awaits a read, and a
// positive cursor denotes the first unacknowledged byte plus one.
const Cat = u16;
const chunk = @sizeOf(@FieldType(State, "input"));
comptime {
    std.debug.assert(chunk <= std.math.maxInt(Cat));
}

fn streamCat(ctx: *kernel.Context) kernel.Action {
    if (ctx.state.len < @sizeOf(Cat) or ctx.broken) return .fail;
    const cursor: *Cat = @ptrCast(ctx.state.ptr);
    if (ctx.initial) return .{ .read = chunk };
    if (ctx.eof) return .{ .exit = 0 };
    if (ctx.input.len == 0 or ctx.input.len > chunk) return .fail;
    var sent: u32 = 0;
    if (cursor.* != 0) {
        sent = utils.Stream.advance(cursor.* - 1, @intCast(ctx.input.len), ctx.count) catch
            return .fail;
        if (sent == ctx.input.len) {
            cursor.* = 0;
            return .{ .read = chunk };
        }
    }
    cursor.* = @intCast(sent + 1);
    return .{ .stdout = ctx.input[sent..] };
}

/// The stored registry links only the argument-free tag 1 cat continuation.
pub fn pollCat(ctx: *kernel.Context) kernel.Action {
    if (!eq(ctx.name, "cat") or ctx.args.len != 0 or ctx.host != null) return .fail;
    return pollUtility(ctx, &.{}, true);
}

fn pollUtility(ctx: *kernel.Context, env: []const utils.Entry, comptime cat_only: bool) kernel.Action {
    if (ctx.state.len < @sizeOf(State) or ctx.broken) return .fail;
    const state: *State = @ptrCast(ctx.state.ptr);
    const cat = cat_only or eq(ctx.name, "cat");
    if (cat_only and ctx.initial) return .{ .read = state.input.len };
    if (ctx.initial) return start(ctx, state, env);
    switch (state.stage) {
        0 => {
            if (ctx.eof) return if (cat_only) .{ .exit = 0 } else finish(ctx, state, env);
            if (ctx.input.len == 0) return .fail;
            if (cat) {
                state.output.append(ctx.input) catch return .fail;
                state.stage = 1;
                return emit(state);
            }
            if (state.size > state.input.len or ctx.input.len > state.input.len - state.size)
                return .fail;
            @memcpy(state.input[state.size..][0..ctx.input.len], ctx.input);
            state.size += @intCast(ctx.input.len);
            return .{ .read = @intCast(@max(1, state.input.len - state.size)) };
        },
        1 => {
            state.output.acknowledge(ctx.count) catch return .fail;
            if (cat and ctx.args.len != 0 and !eq(ctx.args[0], "-")) return emit(state);
            if (cat and state.output.total == 0) {
                state.stage = 0;
                return .{ .read = state.input.len };
            }
            return emit(state);
        },
        2 => return if (ctx.count == state.errors) .{ .exit = state.status } else .fail,
        3, 4 => {
            if (cat_only) return .fail;
            const bytes = switch (ctx.reply orelse return .fail) {
                .ok => |data| data,
                .missing => return .{ .exit = if (eq(ctx.name, "rm")) 0 else 1 },
                .denied, .uncertain => return .fail,
            };
            if (ctx.args.len == 0) return .fail;
            if (state.stage == 3) {
                if (eq(ctx.name, "cp")) {
                    if (ctx.args.len != 2) return .fail;
                    state.stage = 4;
                    return .{ .file = .{
                        .kind = .write,
                        .id = 2,
                        .path = ctx.args[1],
                        .data = bytes,
                    } };
                }
                if (bytes.len > state.input.len) return .{ .exit = 125 };
                @memcpy(state.input[0..bytes.len], bytes);
                state.size = @intCast(bytes.len);
                return compute(ctx, state, env);
            }
            if (!eq(ctx.name, "tee")) return .{ .exit = 0 };
            if (state.size > state.input.len) return .fail;
            state.output.append(state.input[0..state.size]) catch return .fail;
            state.stage = 1;
            return emit(state);
        },
        else => return .fail,
    }
}

/// A finite cat offers its entire last read to a sink that accepts the full chunk.
/// No other utility, partial acknowledgment or diagnostic has this continuation.
pub fn catStage(bytes: []align(8) const u8, input: []const u8) ?u8 {
    const state: *const State = @ptrCast(bytes.ptr);
    if (state.size != 0 or state.errors != 0 or state.status != 0 or state.output.sent != 0)
        return null;
    if (state.stage == 0 and state.output.total == 0) return 0;
    if (state.stage != 1 or state.output.total != input.len or input.len == 0) return null;
    if (!std.mem.eql(u8, state.output.bytes[0..input.len], input)) return null;
    return 1;
}

/// Rebuild the live tag 1 cat fields. Never persist scratch or unused buffer tails.
pub fn resumeCat(bytes: []align(8) u8, stage: u8, input: []const u8) void {
    const state: *State = @ptrCast(bytes.ptr);
    std.debug.assert(stage <= 1);
    std.debug.assert(input.len <= state.output.bytes.len);
    state.stage = stage;
    state.size = 0;
    state.status = 0;
    state.errors = 0;
    state.output.sent = 0;
    state.output.total = if (stage == 1) @intCast(input.len) else 0;
    if (stage == 1) @memcpy(state.output.bytes[0..input.len], input);
}
