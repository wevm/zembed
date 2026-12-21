//! Nested runs of the interpreter. `subprocess` starts `sys.executable` as a fresh machine in
//! the same sandbox, so a child shares its parent's volume and clock and spends its fuel. No
//! host process starts. The child parses CPython's command line, runs to its end, and returns
//! its exit status and output, which the parent's `posix` delivers to the child's pipes.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const natives = @import("natives.zig");
const coll = @import("coll.zig");
const text = @import("text.zig");
const seq = @import("seq.zig");
const object = @import("object.zig");
const gc = @import("gc.zig");
const image = @import("image.zig");
const compiler = @import("compiler.zig");

const Vm = vm_mod.Vm;
const Err = vm_mod.Err;
const Value = heap_mod.Value;
const Args = natives.Args;

/// The deepest chain of nested runs.
const max_nest: u8 = 4;
/// The deepest level of the sandbox's call tree, `max_depth` in src/abi/contract.zon.
const max_level: u8 = 16;
/// The most fuel a child spends after its prelude. A child runs inside one call of its
/// parent, where no alarm interrupts it, so a child that never ends stops here as if killed.
const child_fuel: u64 = 100_000_000;
/// The smallest arena a child starts in. Its realm image alone takes about a megabyte.
const min_heap: usize = 1 << 20;

/// What the command line asks the child to run.
const Command = struct {
    /// `-c` source, a script path, a module name, or empty for standard input.
    target: []const u8 = "",
    kind: enum { code, script, module, stdin } = .stdin,
    /// The arguments after the target, which become `sys.argv[1:]`.
    rest: []const []const u8 = &.{},
    warn: std.ArrayList([]const u8) = .empty,
    xopt: std.ArrayList([]const u8) = .empty,
    isolated: bool = false,
    ignore_env: bool = false,
    safe_path: bool = false,
};

/// Parses CPython's options from `argv[1..]`. Single-letter flags combine, and `-c`, `-m`,
/// `-W` and `-X` take the rest of their argument or the next one.
fn parse(gpa: std.mem.Allocator, argv: []const []const u8) error{ OutOfMemory, Usage }!Command {
    var cmd: Command = .{};
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--")) {
            i += 1;
            break;
        }
        if (arg.len < 2 or arg[0] != '-') break;
        if (arg[1] == '-') continue;
        var j: usize = 1;
        while (j < arg.len) : (j += 1) {
            const flag = arg[j];
            if (std.mem.indexOfScalar(u8, "cmWX", flag) == null) {
                switch (flag) {
                    'I' => cmd.isolated = true,
                    'E' => cmd.ignore_env = true,
                    'P' => cmd.safe_path = true,
                    else => {},
                }
                continue;
            }
            const value = if (j + 1 < arg.len) arg[j + 1 ..] else blk: {
                i += 1;
                if (i >= argv.len) return error.Usage;
                break :blk argv[i];
            };
            switch (flag) {
                'c', 'm' => {
                    cmd.kind = if (flag == 'c') .code else .module;
                    cmd.target = value;
                    cmd.rest = argv[i + 1 ..];
                    return cmd;
                },
                'W' => try cmd.warn.append(gpa, value),
                else => try cmd.xopt.append(gpa, value),
            }
            break;
        }
    }
    if (i < argv.len and !std.mem.eql(u8, argv[i], "-")) {
        cmd.kind = .script;
        cmd.target = argv[i];
    }
    cmd.rest = if (i < argv.len) argv[i + 1 ..] else &.{};
    return cmd;
}

/// The lazy imports mode the command line or `PYTHON_LAZY_IMPORTS` selects (PEP 810), with
/// the name of its source for a message, or null for the default.
const LazyMode = struct { value: []const u8, source: []const u8 };

fn lazyMode(cmd: Command, env: []const []const u8) ?LazyMode {
    var mode: ?LazyMode = null;
    if (!cmd.isolated and !cmd.ignore_env) for (env) |entry| {
        const key = "PYTHON_LAZY_IMPORTS=";
        if (std.mem.startsWith(u8, entry, key) and entry.len > key.len) {
            mode = .{ .value = entry[key.len..], .source = "PYTHON_LAZY_IMPORTS" };
        }
    };
    for (cmd.xopt.items) |x| if (std.mem.startsWith(u8, x, "lazy_imports=")) {
        mode = .{ .value = x["lazy_imports=".len..], .source = "-X lazy_imports" };
    };
    assert(mode == null or mode.?.source.len > 0);
    return mode;
}

/// Strings of a list or tuple of str, copied into `gpa`.
fn strings(vm: *Vm, gpa: std.mem.Allocator, v: Value) Err![]const []const u8 {
    const kind = if (v.isRef()) vm.heap.kind(v.asRef()) else null;
    const items: []const Value = if (kind == .list)
        coll.listItems(vm, v.asRef())
    else if (kind == .tuple)
        object.tupleItems(vm, v.asRef())
    else
        return vm.typeError("expected a list of str", .{});
    const out = gpa.alloc([]const u8, items.len) catch return error.NeedGc;
    for (items, 0..) |item, i| {
        if (!text.isStr(vm, item)) return vm.typeError("expected a list of str", .{});
        out[i] = gpa.dupe(u8, text.slice(vm, item)) catch return error.NeedGc;
    }
    return out;
}

/// `run_python(argv, cwd, env, stdin, merge, path)`: run `argv` as a nested interpreter and
/// return `(status, stdout, stderr)`. `env` holds `KEY=VALUE` strings, `path` the parent's
/// library directories, and `merge` sends the child's stderr to its stdout.
pub fn runPython(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 6) return vm.typeError("run_python() takes 6 arguments", .{});
    if (vm.nest >= max_nest) return vm.raiseMsg(.BlockingIOError, "[Errno 11] Resource temporarily unavailable");
    // A nested run is one more level of the sandbox's call tree, as a child cell is.
    if (vm.level >= max_level) return error.Limit;
    var arena = std.heap.ArenaAllocator.init(vm.gpa);
    defer arena.deinit();
    const gpa = arena.allocator();
    const argv = try strings(vm, gpa, a.at(0));
    const cwd = if (text.isStr(vm, a.at(1))) gpa.dupe(u8, text.slice(vm, a.at(1))) catch return error.NeedGc else vm.cwd;
    const env = try strings(vm, gpa, a.at(2));
    const stdin = gpa.dupe(u8, seq.bytesOf(vm, a.at(3))) catch return error.NeedGc;
    const path = try strings(vm, gpa, a.at(5));
    if (argv.len == 0) return vm.raiseMsg(.ValueError, "argv must not be empty");
    const cmd = parse(gpa, argv) catch |err| switch (err) {
        error.OutOfMemory => return error.NeedGc,
        error.Usage => return outcome(vm, 2, "", "Argument expected for the option\n"),
    };
    if (lazyMode(cmd, env)) |mode| {
        if (!std.mem.eql(u8, mode.value, "all") and !std.mem.eql(u8, mode.value, "normal")) {
            const fmt = "Fatal Python error: config_init_lazy_imports: {s}: invalid value; " ++
                "expected 'all' or 'normal'\nPython runtime state: preinitialized\n\n";
            const message = gpa.print(fmt, .{mode.source}) catch return error.NeedGc;
            return outcome(vm, 1, "", message);
        }
    }
    // The child's heap comes out of the parent's budget: the arena above the parent's live
    // cells. Each level then holds less, so a chain of `max_nest` runs stays within the
    // memory the outermost run was given.
    assert(vm.heap.top <= vm.heap.bytes.len);
    const memory_len = (vm.heap.bytes.len - vm.heap.top) & ~@as(usize, 7);
    if (memory_len < min_heap) return vm.raiseMsg(.MemoryError, "");
    const raw = vm.gpa.rawAlloc(memory_len, .@"8", @returnAddress()) orelse return vm.raiseMsg(.MemoryError, "");
    const memory: []align(8) u8 = @alignCast(raw[0..memory_len]);
    defer vm.gpa.rawFree(memory, .@"8", @returnAddress());
    // Raw allocations skip the safe modes' fill, so the child touches only the pages it uses.
    const marks_len = vm.marks.len * 4;
    const marks_raw = vm.gpa.rawAlloc(marks_len, .of(u32), @returnAddress()) orelse
        return vm.raiseMsg(.MemoryError, "");
    const marks: []u32 = @ptrCast(@alignCast(marks_raw[0..marks_len]));
    defer vm.gpa.rawFree(std.mem.sliceAsBytes(marks), .of(u32), @returnAddress());
    const child = vm.gpa.create(Vm) catch return vm.raiseMsg(.MemoryError, "");
    defer vm.gpa.destroy(child);
    child.* = .{
        .heap = .init(memory),
        .marks = marks,
        .gpa = vm.gpa,
        .fuel = image.prelude_fuel,
        .files = vm.files,
        .host = vm.host,
        .tools = vm.tools,
        .stdin = stdin,
        .cwd = cwd,
        .argv = argv,
        .env = env,
        .nest = vm.nest + 1,
        .level = vm.level + 1,
        .stderr_to_stdout = a.at(4) == .true,
    };
    defer {
        child.stdout.deinit(vm.gpa);
        child.stderr.deinit(vm.gpa);
        if (child.ucd_table) |t| t.free(child);
    }
    const status = run(vm, child, gpa, cmd, path) catch |err| switch (err) {
        error.OutOfMemory => return vm.raiseMsg(.MemoryError, ""),
        error.PreludeFailed => return vm.raiseMsg(.OSError, "the nested interpreter failed to start"),
        error.Limit => return error.Limit,
    };
    return outcome(vm, status, child.stdout.items, child.stderr.items);
}

fn outcome(vm: *Vm, status: i64, out: []const u8, err: []const u8) Err!Value {
    const s = Value.small(status).?;
    const o = try seq.newBytes(vm, out);
    const e = try seq.newBytes(vm, err);
    return object.newTuple(vm, &.{ s, o, e });
}

/// Starts the child's prelude and command, runs it on the parent's fuel, and returns its exit
/// status. A child that runs out of fuel ends as if killed, with status -9.
/// The parent pays for the child's start as for the work of copying its realm image: one unit
/// per 8 bytes of the heap the start leaves, on top of every unit the child spends.
fn run(vm: *Vm, child: *Vm, gpa: std.mem.Allocator, cmd: Command, path: []const []const u8) error{ OutOfMemory, PreludeFailed, Limit }!i64 {
    try image.start(child);
    const started = image.prelude_fuel -| child.fuel;
    vm.charge(started + child.heap.top / 8) catch return error.Limit;
    child.fuel = @min(vm.fuel, child_fuel);
    const before = child.fuel;
    const source = try sourceOf(child, gpa, cmd);
    const filename = switch (cmd.kind) {
        .code => "<string>",
        .script => cmd.target,
        .module => "<run_module>",
        .stdin => "<stdin>",
    };
    var tries: u32 = 0;
    while (true) : (tries += 1) {
        if (tries == 2) return error.OutOfMemory;
        setup(child, gpa, cmd, path) catch |err| switch (err) {
            error.NeedGc => {
                gc.collect(child);
                continue;
            },
            else => return error.OutOfMemory,
        };
        child.start(source, filename) catch |err| switch (err) {
            error.NeedGc => {
                gc.collect(child);
                continue;
            },
            else => return error.OutOfMemory,
        };
        break;
    }
    const status: i64 = while (true) {
        switch (child.run(child.fuel)) {
            .paused => {},
            .done => |r| break if (r.limited != null) -9 else r.status,
        }
    };
    vm.fuel -|= before -| child.fuel;
    return status;
}

/// The child's main source: the `-c` text, the script, a call of `runpy` for `-m`, or stdin.
fn sourceOf(child: *Vm, gpa: std.mem.Allocator, cmd: Command) error{OutOfMemory}![]const u8 {
    return switch (cmd.kind) {
        .code => cmd.target,
        .stdin => child.stdin,
        .module => try gpa.print("import runpy\nrunpy._run_module_as_main({f})\n", .{std.json.fmt(cmd.target, .{})}),
        .script => blk: {
            const files = child.files orelse break :blk "";
            var out: std.ArrayList(u8) = .empty;
            const full = if (cmd.target.len > 0 and cmd.target[0] == '/') cmd.target else try std.fs.path.join(gpa, &.{ child.cwd, cmd.target });
            files.read(files.context, full, &out, gpa) catch |err| {
                if (err == error.IsDirectory) break :blk try mainOf(gpa, cmd, full);
                if (err == error.NotDirectory and inZip(child, gpa, full))
                    break :blk try mainOf(gpa, cmd, full);
                break :blk try gpa.print("import sys\nsys.stderr.write({f})\nsys.exit(2)\n", .{std.json.fmt(try gpa.print("python: can't open file {s}: [Errno 2] No such file or directory\n", .{full}), .{})});
            };
            if (std.mem.startsWith(u8, out.items, "PK\x03\x04")) break :blk try mainOf(gpa, cmd, full);
            // A script that declares its encoding runs through `runpy`, whose `compile`
            // decodes it.
            if (compiler.declaresEncoding(out.items)) {
                const shown = std.json.fmt(full, .{});
                break :blk try gpa.print("import runpy\nrunpy.run_path({f}, run_name='__main__')\n", .{shown});
            }
            break :blk out.items;
        },
    };
}

/// Whether `full` names a directory inside a zip file, as `archive.zip/package` does, which
/// `zipimport` reads. Checks at most 16 parent paths.
fn inZip(child: *Vm, gpa: std.mem.Allocator, full: []const u8) bool {
    const files = child.files orelse return false;
    assert(full.len > 0);
    var p = full;
    var depth: u32 = 0;
    while (depth < 16) : (depth += 1) {
        p = std.fs.path.dirnamePosix(p) orelse return false;
        const st = files.stat(files.context, p) catch |err| {
            if (err == error.NotDirectory) continue;
            return false;
        };
        if (st.directory) return false;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        files.read(files.context, p, &out, gpa) catch return false;
        return std.mem.startsWith(u8, out.items, "PK\x03\x04");
    }
    return false;
}

/// The source that runs a directory's or a zip file's `__main__` module, as CPython does when
/// its script argument names one. The path itself becomes `sys.path[0]`, in place of the
/// script's directory, so the import system finds `__main__` there.
fn mainOf(gpa: std.mem.Allocator, cmd: Command, full: []const u8) error{OutOfMemory}![]const u8 {
    assert(cmd.kind == .script);
    assert(full.len > 0);
    const replace = !cmd.isolated and !cmd.safe_path;
    const place = if (replace) "sys.path[0] = " else "sys.path.insert(0, ";
    const close = if (replace) "" else ")";
    const call = "runpy._run_module_as_main('__main__', False)";
    const shown = std.json.fmt(full, .{});
    return gpa.print("import sys, runpy\n{s}{f}{s}\n{s}\n", .{ place, shown, close, call });
}

/// Sets the child's `sys.argv`, `sys.path`, `sys.warnoptions` and `sys._xoptions`.
fn setup(child: *Vm, gpa: std.mem.Allocator, cmd: Command, path: []const []const u8) Err!void {
    const sys = child.roots.sys;
    const argv = try coll.newList(child, &.{});
    const first: []const u8 = switch (cmd.kind) {
        .code => "-c",
        .module => "-m",
        .script => cmd.target,
        .stdin => "",
    };
    try coll.listAppend(child, argv.asRef(), try text.newStr(child, first));
    for (cmd.rest) |arg| try coll.listAppend(child, argv.asRef(), try text.newStr(child, arg));
    try coll.dictSet(child, sys, try text.intern(child, "argv"), argv);
    const list = try coll.newList(child, &.{});
    if (!cmd.isolated and !cmd.safe_path) {
        const dir = if (cmd.kind == .script) std.fs.path.dirnamePosix(cmd.target) orelse "" else "";
        const shown = if (dir.len == 0) child.cwd else dir;
        const first_dir = try text.newStr(child, shown);
        try coll.listAppend(child, list.asRef(), first_dir);
        // The module getattr error compares a module's directory with this first entry.
        try coll.dictSet(child, child.roots.prelude, try text.intern(child, "_path0"), first_dir);
    }
    if (!cmd.isolated and !cmd.ignore_env) {
        for (child.env) |entry| {
            if (!std.mem.startsWith(u8, entry, "PYTHONPATH=")) continue;
            var parts = std.mem.splitScalar(u8, entry["PYTHONPATH=".len..], ':');
            while (parts.next()) |p| if (p.len > 0) try coll.listAppend(child, list.asRef(), try text.newStr(child, p));
        }
    }
    for (path) |p| try coll.listAppend(child, list.asRef(), try text.newStr(child, p));
    try coll.dictSet(child, sys, try text.intern(child, "path"), list);
    const warn = try coll.newList(child, &.{});
    if (!cmd.isolated and !cmd.ignore_env) {
        for (child.env) |entry| {
            if (!std.mem.startsWith(u8, entry, "PYTHONWARNINGS=")) continue;
            var parts = std.mem.splitScalar(u8, entry["PYTHONWARNINGS=".len..], ',');
            while (parts.next()) |w| if (w.len > 0) try coll.listAppend(child, warn.asRef(), try text.newStr(child, w));
        }
    }
    for (cmd.warn.items) |w| try coll.listAppend(child, warn.asRef(), try text.newStr(child, w));
    try coll.dictSet(child, sys, try text.intern(child, "warnoptions"), warn);
    const xopt = (try coll.newDict(child, 4)).asRef();
    for (cmd.xopt.items) |x| {
        const eq = std.mem.indexOfScalar(u8, x, '=');
        const key = try text.newStr(child, if (eq) |e| x[0..e] else x);
        try coll.dictSet(child, xopt, key, if (eq) |e| try text.newStr(child, x[e + 1 ..]) else .true);
    }
    try coll.dictSet(child, sys, try text.intern(child, "_xoptions"), .ref(xopt));
    if (lazyMode(cmd, child.env)) |mode| {
        // The prelude's `_lazy_state` holds whether the mode is "all" and its name.
        const name = try text.newStr(child, mode.value);
        const state = try child.preludeValue("_lazy_state");
        const items = coll.listItems(child, state.asRef());
        assert(items.len == 3);
        items[0] = .boolean(std.mem.eql(u8, mode.value, "all"));
        items[1] = name;
    }
    try setFlags(child, cmd);
    _ = gpa;
}

/// Sets the child's `sys.flags` from its command line and environment, as CPython's start
/// does: `-I` isolates it, `-E` or `-I` ignores the environment, `-P`, `-I` or `PYTHONSAFEPATH`
/// keeps the script's directory off the path, and `-X dev` or `PYTHONDEVMODE` selects the
/// development mode. The image holds the flags of a run that ignores its environment.
fn setFlags(child: *Vm, cmd: Command) Err!void {
    const key = try text.intern(child, "flags");
    const flags = try coll.dictGet(child, child.roots.sys, key) orelse return;
    if (!flags.isRef() or child.heap.kind(flags.asRef()) != .tuple) return;
    const items = object.tupleItems(child, flags.asRef());
    assert(items.len > 16);
    const ignore_env = cmd.isolated or cmd.ignore_env;
    var dev = !ignore_env and envSet(child, "PYTHONDEVMODE");
    for (cmd.xopt.items) |x| dev = dev or std.mem.eql(u8, x, "dev");
    const safe_env = !ignore_env and envSet(child, "PYTHONSAFEPATH");
    const safe = cmd.isolated or cmd.safe_path or safe_env;
    // The fields of `_sys_setup` in the prelude: ignore_environment, isolated, dev_mode and
    // safe_path.
    items[7] = Value.small(@intFromBool(ignore_env)).?;
    items[12] = Value.small(@intFromBool(cmd.isolated)).?;
    items[13] = .boolean(dev);
    items[16] = .boolean(safe);
}

/// Whether the child's environment sets `name` to a value that is not empty.
fn envSet(child: *const Vm, name: []const u8) bool {
    assert(name.len > 0);
    for (child.env) |entry| {
        if (entry.len <= name.len + 1 or !std.mem.startsWith(u8, entry, name)) continue;
        if (entry[name.len] == '=') return true;
    }
    return false;
}

/// `spawn_env()`: the environment a nested run received, as a dict of bytes, as POSIX's
/// `posix.environ` holds it.
pub fn spawnEnv(vm: *Vm, a: Args) Err!Value {
    assert(a.count() == 0);
    const d = (try coll.newDict(vm, @intCast(vm.env.len))).asRef();
    for (vm.env) |entry| {
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        try coll.dictSet(vm, d, try seq.newBytes(vm, entry[0..eq]), try seq.newBytes(vm, entry[eq + 1 ..]));
    }
    return .ref(d);
}
