//! The `jq` command, as jq 1.7.1 behaves: its options, its inputs from files or standard
//! input, the output formats, and its exit statuses (src/main.c). The program is parsed
//! once after the prelude's definitions, and each input runs on `eval.zig`'s machine with
//! every value in one arena that ends with the command.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the jq machine holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const interp = @import("../interp.zig");
const json = @import("json.zig");
const parse = @import("parse.zig");
const eval = @import("eval.zig");
const prelude = @import("prelude.zig");
const Value = json.Value;
const Shell = interp.Shell;

const Options = struct {
    null_input: bool = false,
    raw: bool = false,
    join: bool = false,
    nul: bool = false,
    ascii: bool = false,
    compact: bool = false,
    slurp: bool = false,
    raw_input: bool = false,
    exit_status: bool = false,
    sort: bool = false,
    color: bool = false,
    tab: bool = false,
    seq: bool = false,
    stream: bool = false,
    indent: u32 = 2,
    filter: ?Bytes = null,
    files: std.ArrayList(Bytes) = .empty,
    named: std.ArrayList(json.Pair) = .empty,
    positional: std.ArrayList(Value) = .empty,
};

const State = struct {
    sh: *Shell,
    a: Allocator,
    o: *const Options,
    out: std.ArrayList(u8) = .empty,
    sources: []const Bytes,
    next_source: u32 = 0,
    reader: ?json.Reader = null,
    current: Value = .null,
    lines: ?std.mem.SplitIterator(u8, .scalar) = null,
    status: u8 = 0,
    outputs: u32 = 0,
    last: Value = .null,
    open_failed: bool = false,
    stdin_used: bool = false,
    slurped: bool = false,
    events: []const Value = &.{},
    event: u32 = 0,
};

fn usage(sh: *Shell, text: Bytes) u8 {
    assert(text.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    sh.write(2, text) catch {};
    sh.write(
        2,
        "Use jq --help for help with command-line options,\n" ++
            "or see the jq manpage, or online docs  at https://jqlang.github.io/jq\n",
    ) catch {};
    return 2;
}

fn parseArgs(sh: *Shell, a: Allocator, argv: []const Bytes, o: *Options) !?u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var i: u32 = 1;
    var rest_args: u8 = 0;
    var from_file: ?Bytes = null;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (arg.len < 2 or arg[0] != '-') {
            if (o.filter == null and from_file == null) {
                o.filter = arg;
            } else if (rest_args == 1) {
                try o.positional.append(a, .{ .string = arg });
            } else if (rest_args == 2) {
                var r: json.Reader = .{ .a = a, .src = arg };
                const v = r.next() catch return usage(
                    sh,
                    try a.print("jq: Invalid JSON text passed to --jsonargs\n", .{}),
                );
                try o.positional.append(a, v orelse .null);
            } else try o.files.append(a, arg);
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--")) {
            const r = try long(sh, a, argv, &i, o, &rest_args, &from_file);
            if (r) |status| return status;
            continue;
        }
        for (arg[1..]) |c| {
            switch (c) {
                'n' => o.null_input = true,
                'r' => o.raw = true,
                'j' => {
                    o.raw = true;
                    o.join = true;
                },
                'a' => o.ascii = true,
                'c' => o.compact = true,
                's' => o.slurp = true,
                'R' => o.raw_input = true,
                'e' => o.exit_status = true,
                'S' => o.sort = true,
                'C' => o.color = true,
                'M' => o.color = false,
                'h' => {
                    try sh.write(1, "Usage:\tjq [OPTIONS] FILTER [FILES...]\n");
                    return 0;
                },
                'f' => {
                    i += 1;
                    if (i >= argv.len) return usage(sh, "jq: -f takes a parameter\n");
                    from_file = argv[i];
                },
                'L' => i += 1,
                else => return usage(sh, try a.print("jq: Unknown option: {s}\n", .{arg})),
            }
        }
    }
    if (from_file) |path| if (try readFilter(sh, a, path, o)) |status| return status;
    if (o.filter == null) return usage(sh, "Usage:\tjq [OPTIONS] FILTER [FILES...]\n");
    return null;
}

/// Reads the filter of `-f FILE`, the earlier filter word becoming the first input file.
/// Returns jq's exit status when the file is missing.
fn readFilter(sh: *Shell, a: Allocator, path: Bytes, o: *Options) !?u8 {
    assert(path.len <= max_len);
    assert(o.files.items.len <= max_len);
    if (o.filter) |f| try o.files.insert(a, 0, f);
    o.filter = sh.readPath(a, path) catch {
        try sh.write(
            2,
            try a.print("jq: error: Could not open {s}: No such file or directory\n", .{path}),
        );
        return 2;
    };
    return null;
}

fn long(
    sh: *Shell,
    a: Allocator,
    argv: []const Bytes,
    i: *u32,
    o: *Options,
    rest_args: *u8,
    from_file: *?Bytes,
) !?u8 {
    assert(i.* < argv.len);
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const arg = argv[i.*];
    const eql = std.mem.eql;
    const flags = .{
        .{ "--null-input", "null_input" },   .{ "--raw-output", "raw" },
        .{ "--ascii-output", "ascii" },      .{ "--compact-output", "compact" },
        .{ "--slurp", "slurp" },             .{ "--raw-input", "raw_input" },
        .{ "--exit-status", "exit_status" }, .{ "--sort-keys", "sort" },
        .{ "--color-output", "color" },      .{ "--tab", "tab" },
        .{ "--seq", "seq" },                 .{ "--stream", "stream" },
    };
    inline for (flags) |f| if (eql(u8, arg, f[0])) {
        @field(o, f[1]) = true;
        return null;
    };
    if (eql(u8, arg, "--join-output")) {
        o.raw = true;
        o.join = true;
        return null;
    }
    if (eql(u8, arg, "--raw-output0")) {
        o.raw = true;
        o.nul = true;
        return null;
    }
    if (eql(u8, arg, "--monochrome-output")) {
        o.color = false;
        return null;
    }
    if (eql(u8, arg, "--args")) {
        rest_args.* = 1;
        return null;
    }
    if (eql(u8, arg, "--jsonargs")) {
        rest_args.* = 2;
        return null;
    }
    if (eql(u8, arg, "--version")) {
        try sh.write(1, "jq-1.7.1\n");
        return 0;
    }
    if (eql(u8, arg, "--from-file")) {
        i.* += 1;
        if (i.* >= argv.len) return usage(sh, "jq: --from-file takes a parameter\n");
        from_file.* = argv[i.*];
        return null;
    }
    if (eql(u8, arg, "--indent")) {
        i.* += 1;
        if (i.* >= argv.len) return usage(sh, "jq: --indent takes one parameter\n");
        const n = std.fmt.parseInt(i32, argv[i.*], 10) catch -2;
        if (n < -1 or n > 7) return usage(sh, "jq: --indent takes a number between -1 and 7\n");
        o.indent = if (n < 0) 0 else @intCast(n);
        assert(o.indent <= 7);
        return null;
    }
    return named(sh, a, argv, i, o, arg);
}

fn named(sh: *Shell, a: Allocator, argv: []const Bytes, i: *u32, o: *Options, arg: Bytes) !?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const eql = std.mem.eql;
    const kinds = [_]Bytes{ "--arg", "--argjson", "--slurpfile", "--rawfile" };
    const k = for (kinds, 0..) |kind, k| {
        if (eql(u8, arg, kind)) break k;
    } else return usage(sh, try a.print("jq: Unknown option: {s}\n", .{arg}));
    if (i.* + 2 >= argv.len) return usage(
        sh,
        try a.print("jq: {s} takes two parameters (e.g. {s} varname value)\n", .{ arg, arg }),
    );
    const name = argv[i.* + 1];
    const text = argv[i.* + 2];
    i.* += 2;
    assert(i.* < argv.len);
    const v: Value = switch (k) {
        0 => .{ .string = text },
        1 => blk: {
            var r: json.Reader = .{ .a = a, .src = text };
            const x = r.next() catch null;
            break :blk x orelse return usage(
                sh,
                try a.print("jq: Invalid JSON text passed to --argjson\n", .{}),
            );
        },
        else => blk: {
            const data = sh.readPath(a, text) catch {
                try sh.write(
                    2,
                    try a.print(
                        "jq: error: Could not open {s}: No such file or directory\n",
                        .{text},
                    ),
                );
                return 2;
            };
            if (k == 3) break :blk .{ .string = data };
            var r: json.Reader = .{ .a = a, .src = data };
            var items: std.ArrayList(Value) = .empty;
            while (r.next() catch null) |x| try items.append(a, x);
            break :blk .{ .array = items.items };
        },
    };
    try o.named.append(a, .{ .key = name, .value = v });
    return null;
}

/// Runs `jq` with its arguments.
pub fn jq(sh: *Shell, argv: []const Bytes) interp.Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(argv.len > 0);
    var arena: std.heap.ArenaAllocator = .init(sh.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var o: Options = .{};
    if (try parseArgs(sh, a, argv, &o)) |status| return status;
    const src = try std.mem.concat(a, u8, &.{ prelude.text, o.filter.? });
    assert(src.len >= prelude.text.len);
    const tree = parse.parse(a, src) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Syntax => {
            try sh.write(
                2,
                try a.print(
                    "jq: error: syntax error, unexpected INVALID_CHARACTER " ++
                        "(Unix shell quoting issues?) at <top-level>, line 1:\n" ++
                        "{s}\njq: 1 compile error\n",
                    .{o.filter.?},
                ),
            );
            return 3;
        },
    };
    return run(sh, a, &tree, &o);
}

fn run(sh: *Shell, a: Allocator, tree: *const parse.Tree, o: *const Options) interp.Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var st: State = .{ .sh = sh, .a = a, .o = o, .sources = o.files.items };
    var m: eval.Machine = .{
        .a = a,
        .tree = tree,
        .fuel = &sh.fuel,
        .host = .{
            .context = &st,
            .output = output,
            .message = message,
            .input = nextInput,
            .filename = filename,
        },
        .env = environment(sh, a) catch return error.OutOfMemory,
    };
    const globals = bindings(&m, o) catch return error.OutOfMemory;
    assert(globals != null);
    const halted = drive(&m, &st, globals) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Limit => return error.Limit,
        error.Halt => unreachable,
        error.Compile => {
            try sh.write(1, st.out.items);
            return 3;
        },
    };
    try sh.write(1, st.out.items);
    if (halted) return m.halt_status orelse 0;
    if (st.open_failed) return 2;
    return st.status;
}

/// Runs every input. Returns whether the program halted.
fn drive(m: *eval.Machine, st: *State, globals: ?*const eval.Env) eval.Error!bool {
    assert(st.next_source <= st.sources.len);
    assert(st.outputs == 0);
    if (st.o.null_input) return runOne(m, st, m.tree.root, .null, globals);
    while (nextInput(st)) |v| {
        if (try runOne(m, st, m.tree.root, v, globals)) return true;
    }
    return false;
}

/// Runs one input. Returns whether the program halted.
fn runOne(
    m: *eval.Machine,
    st: *State,
    root: u32,
    v: Value,
    env: ?*const eval.Env,
) eval.Error!bool {
    assert(st.next_source <= st.sources.len);
    assert(st.sh.frames.items.len <= interp.max_frames);
    st.outputs = 0;
    m.run(root, v, env) catch |e| switch (e) {
        error.Halt => return true,
        else => return e,
    };
    if (m.failed) |err| {
        const text = if (err == .string)
            try st.a.print("jq: error (at {s}): {s}\n", .{ where(st), err.string })
        else
            try st.a.print(
                "jq: error (at {s}) (not a string): {s}\n",
                .{ where(st), try json.stringify(st.a, err) },
            );
        message(st, text);
        st.status = 5;
        return false;
    }
    st.status = blk: {
        if (!st.o.exit_status) break :blk 0;
        if (st.outputs == 0) break :blk 4;
        assert(st.outputs != 0);
        break :blk if (st.last.truthy()) 0 else 1;
    };
    return false;
}

fn where(st: *const State) Bytes {
    assert(st.next_source <= st.sources.len);
    assert(st.sh.frames.items.len <= interp.max_frames);
    if (st.o.null_input) return "<unknown>";
    return "<stdin>:1";
}

fn bindings(m: *eval.Machine, o: *const Options) eval.Error!?*const eval.Env {
    assert(o.positional.items.len <= max_len);
    assert(o.named.items.len <= max_len);
    var env: ?*const eval.Env = null;
    for (o.named.items) |p| env = try m.bind(
        env,
        .{ .name = p.key, .kind = .value, .value = p.value },
    );
    const pairs = try m.a.alloc(json.Pair, 2);
    pairs[0] = .{ .key = "positional", .value = .{ .array = o.positional.items } };
    pairs[1] = .{ .key = "named", .value = .{ .object = o.named.items } };
    return m.bind(env, .{ .name = "ARGS", .kind = .value, .value = .{ .object = pairs } });
}

fn environment(sh: *Shell, a: Allocator) eval.Error!Value {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const list = sh.exported(a) catch return error.OutOfMemory;
    const pairs = try a.alloc(json.Pair, list.len);
    for (pairs, list) |*p, e| p.* = .{ .key = e.name, .value = .{ .string = e.value } };
    return .{ .object = pairs };
}

fn output(ctx: *anyopaque, v: Value) eval.Error!void {
    const st: *State = @ptrCast(@alignCast(ctx));
    assert(st.next_source <= st.sources.len);
    assert(st.outputs < std.math.maxInt(u32));
    const o = st.o;
    st.outputs += 1;
    st.last = v;
    if (o.seq) try st.out.append(st.a, 0x1e);
    if (o.raw and v == .string) {
        try st.out.appendSlice(st.a, v.string);
        assert(st.out.items.len >= v.string.len);
    } else {
        try json.write(st.a, &st.out, v, .{
            .indent = if (o.compact) 0 else o.indent,
            .tab = o.tab and !o.compact,
            .sort = o.sort,
            .ascii = o.ascii,
            .color = o.color,
        });
    }
    if (o.nul) {
        try st.out.append(st.a, 0);
    } else if (!o.join) try st.out.append(st.a, '\n');
    if (st.out.items.len > 1 << 16) {
        st.sh.write(1, st.out.items) catch {};
        st.out.clearRetainingCapacity();
    }
}

fn message(ctx: *anyopaque, text: Bytes) void {
    assert(text.len <= max_len);
    const st: *State = @ptrCast(@alignCast(ctx));
    assert(st.next_source <= st.sources.len);
    st.sh.write(1, st.out.items) catch {};
    st.out.clearRetainingCapacity();
    st.sh.write(2, text) catch {};
}

fn filename(ctx: *anyopaque) Value {
    const st: *State = @ptrCast(@alignCast(ctx));
    assert(st.next_source <= st.sources.len);
    return st.current;
}

/// Opens the next source. Returns its text, or null when none is left.
fn openSource(st: *State) ?Bytes {
    assert(st.next_source <= st.sources.len);
    assert(st.sh.frames.items.len <= interp.max_frames);
    for (0..st.sources.len + 2) |_| {
        if (st.sources.len == 0) {
            if (st.stdin_used) return null;
            st.stdin_used = true;
            st.current = .null;
            return st.sh.takeInput();
        }
        if (st.next_source >= st.sources.len) return null;
        assert(st.next_source < st.sources.len);
        const path = st.sources[st.next_source];
        st.next_source += 1;
        const data = st.sh.readPath(st.a, path) catch {
            const text = st.a.print(
                "jq: error: Could not open {s}: No such file or directory\n",
                .{path},
            ) catch return null;
            message(st, text);
            st.open_failed = true;
            continue;
        };
        st.current = .{ .string = path };
        return data;
    }
    return null;
}

/// All the input text, for the slurping modes.
fn allText(st: *State) Bytes {
    assert(st.next_source <= st.sources.len);
    assert(st.sh.frames.items.len <= interp.max_frames);
    var all: std.ArrayList(u8) = .empty;
    while (openSource(st)) |data| all.appendSlice(st.a, data) catch return all.items;
    return all.items;
}

fn nextInput(ctx: *anyopaque) ?Value {
    const st: *State = @ptrCast(@alignCast(ctx));
    assert(st.next_source <= st.sources.len);
    const o = st.o;
    if (o.raw_input) return rawInput(st);
    if (o.slurp) {
        if (st.slurped) return null;
        st.slurped = true;
        var items: std.ArrayList(Value) = .empty;
        while (jsonInput(st)) |v| items.append(st.a, v) catch break;
        return .{ .array = items.items };
    }
    return jsonInput(st);
}

fn rawInput(st: *State) ?Value {
    assert(st.next_source <= st.sources.len);
    assert(st.sh.frames.items.len <= interp.max_frames);
    if (st.o.slurp) {
        if (st.slurped) return null;
        st.slurped = true;
        return .{ .string = allText(st) };
    }
    for (0..st.sources.len + 2) |_| {
        if (st.lines) |*it| {
            if (it.next()) |line| {
                if (it.index == null and line.len == 0) continue;
                return .{ .string = line };
            }
            st.lines = null;
        }
        const data = openSource(st) orelse return null;
        st.lines = std.mem.splitScalar(u8, data, '\n');
    }
    return null;
}

fn jsonInput(st: *State) ?Value {
    assert(st.next_source <= st.sources.len);
    assert(st.sh.frames.items.len <= interp.max_frames);
    if (st.event < st.events.len) {
        st.event += 1;
        return st.events[st.event - 1];
    }
    for (0..st.sources.len + 2) |_| {
        if (st.reader) |*r| {
            const v = r.next() catch {
                const text = st.a.print("jq: parse error: {s} at line {d}, column {d}\n", .{
                    r.message, r.line(), r.column(),
                }) catch return null;
                message(st, text);
                st.status = 5;
                st.reader = null;
                return null;
            };
            if (v) |x| return if (st.o.stream) streamFirst(st, x) else x;
            st.reader = null;
        }
        const data = openSource(st) orelse return null;
        st.reader = .{ .a = st.a, .src = data };
    }
    return null;
}

/// Converts a value into `--stream` events and returns the first of them.
fn streamFirst(st: *State, v: Value) ?Value {
    assert(st.next_source <= st.sources.len);
    st.events = streamEvents(st.a, v) catch return null;
    st.event = 1;
    assert(st.events.len > 0);
    return st.events[0];
}

fn leaf(v: Value) bool {
    return switch (v) {
        .array => |x| x.len == 0,
        .object => |x| x.len == 0,
        else => true,
    };
}

/// Returns the events of `jq --stream`: each leaf with its path, and after the last child
/// of a container, the path to that child alone.
fn streamEvents(a: Allocator, root: Value) Allocator.Error![]const Value {
    const Frame = struct { v: Value, path: []const Value, k: u32 = 0 };
    var events: std.ArrayList(Value) = .empty;
    var stack: std.ArrayList(Frame) = .empty;
    if (leaf(root)) {
        try events.append(a, try pair(a, &.{}, root));
        assert(events.items.len > 0);
        return events.items;
    }
    try stack.append(a, .{ .v = root, .path = &.{} });
    assert(stack.items.len == 1);
    for (0..std.math.maxInt(u32)) |_| {
        const f = &stack.items[stack.items.len - 1];
        const n = if (f.v == .array) f.v.array.len else f.v.object.len;
        assert(n > 0);
        if (f.k >= n) {
            const last: Value = if (f.v == .array)
                Value.num(@floatFromInt(n - 1))
            else
                .{ .string = f.v.object[n - 1].key };
            const path = try std.mem.concat(a, Value, &.{ f.path, &.{last} });
            const one = try a.alloc(Value, 1);
            one[0] = .{ .array = path };
            try events.append(a, .{ .array = one });
            _ = stack.pop();
            if (stack.items.len == 0) break;
            continue;
        }
        const key: Value = if (f.v == .array)
            Value.num(@floatFromInt(f.k))
        else
            .{ .string = f.v.object[f.k].key };
        const child = if (f.v == .array) f.v.array[f.k] else f.v.object[f.k].value;
        f.k += 1;
        const path = try std.mem.concat(a, Value, &.{ f.path, &.{key} });
        if (leaf(child)) {
            try events.append(a, try pair(a, path, child));
        } else try stack.append(a, .{ .v = child, .path = path });
    }
    return events.items;
}

fn pair(a: Allocator, path: []const Value, v: Value) Allocator.Error!Value {
    assert(path.len <= max_len);
    const two = try a.alloc(Value, 2);
    assert(two.len == 2);
    two[0] = .{ .array = path };
    two[1] = v;
    return .{ .array = two };
}
