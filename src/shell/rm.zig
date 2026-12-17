//! `rm` as GNU coreutils 9.7 removes files ("rm invocation"): a directory needs `-r` or `-d`,
//! `-r` removes a tree children first, `-v` names each removal, and `.`, `..` and `/` are
//! refused. Removing a name needs the write bit of its directory. The shell runs without a
//! terminal, so `rm` never prompts.
const std = @import("std");
const assert = std.debug.assert;
const files = @import("files");
const interp = @import("interp.zig");
const builtins = @import("builtins.zig");
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;
/// The most entries one recursive removal visits.
const max_entries = 1 << 20;

const Options = struct {
    force: bool = false,
    recursive: bool = false,
    dir: bool = false,
    verbose: bool = false,
    root: bool = true,
};

/// One entry of a recursive removal. A directory comes back after its children.
const Entry = struct { path: Bytes, open: bool };

fn usage(sh: *Shell, text: Bytes) Error!u8 {
    assert(text.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    try sh.print(2, "rm: {s}\nTry 'rm --help' for more information.\n", .{text});
    return 1;
}

fn long(options: *Options, arg: Bytes) bool {
    assert(arg.len > 2);
    assert(arg[0] == '-');
    const map = std.StaticStringMap(u8).initComptime(.{
        .{ "--force", 'f' },            .{ "--recursive", 'r' },
        .{ "--dir", 'd' },              .{ "--verbose", 'v' },
        .{ "--no-preserve-root", 'n' }, .{ "--preserve-root", 'p' },
        .{ "--one-file-system", 'x' },  .{ "--interactive=never", 'x' },
    });
    switch (map.get(arg) orelse return false) {
        'f' => options.force = true,
        'r' => options.recursive = true,
        'd' => options.dir = true,
        'v' => options.verbose = true,
        'n' => options.root = false,
        'p' => options.root = true,
        else => {},
    }
    return true;
}

/// Parses the options and returns the operands, or null after a usage error.
fn parse(sh: *Shell, options: *Options, argv: []const Bytes) Error!?[]const Bytes {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    var list: std.ArrayList(Bytes) = .empty;
    var done = false;
    for (argv[1..]) |arg| {
        if (done or arg.len < 2 or arg[0] != '-') {
            try list.append(sh.alloc(), arg);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            done = true;
        } else if (arg[1] == '-') {
            if (long(options, arg)) continue;
            const text = try sh.alloc().print("unrecognized option '{s}'", .{arg});
            _ = try usage(sh, text);
            return null;
        } else for (arg[1..]) |c| switch (c) {
            'f' => options.force = true,
            'r', 'R' => options.recursive = true,
            'd' => options.dir = true,
            'v' => options.verbose = true,
            'i', 'I' => options.force = false,
            else => {
                _ = try usage(sh, try sh.alloc().print("invalid option -- '{c}'", .{c}));
                return null;
            },
        };
    }
    assert(list.items.len < argv.len);
    return list.items;
}

/// `rm [OPTION]... [FILE]...`.
pub fn rm(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    var options: Options = .{};
    const operands = try parse(sh, &options, argv) orelse return 1;
    if (operands.len == 0) {
        if (options.force) return 0;
        return usage(sh, "missing operand");
    }
    var status: u8 = 0;
    for (operands) |path| status |= try operand(sh, options, path);
    assert(status <= 1);
    return status;
}

fn failed(sh: *Shell, path: Bytes, what: Bytes) Error!u8 {
    assert(what.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    try sh.print(2, "rm: cannot remove '{s}': {s}\n", .{ path, what });
    return 1;
}

fn reason(err: Error) Bytes {
    assert(@intFromError(err) != 0);
    const text = switch (err) {
        error.NotFound => "No such file or directory",
        error.IsDirectory => "Is a directory",
        error.NotDirectory => "Not a directory",
        error.NotEmpty => "Directory not empty",
        error.Denied => "Permission denied",
        else => "Input/output error",
    };
    assert(text.len > 0);
    return text;
}

fn isDir(meta: files.Meta) bool {
    assert(meta.nlink > 0);
    assert(files.mode_type != 0);
    return meta.mode & files.mode_type == files.mode_directory;
}

fn operand(sh: *Shell, options: Options, path: Bytes) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    // An empty name is no file, though the volume resolves it to the working directory.
    if (path.len == 0) {
        if (options.force) return 0;
        return failed(sh, path, "No such file or directory");
    }
    const bare = std.mem.trimEnd(u8, path, "/");
    const base = bare[if (std.mem.findScalarLast(u8, bare, '/')) |i| i + 1 else 0..];
    const dots = std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..");
    if (options.recursive and bare.len > 0 and dots) {
        try sh.print(2, "rm: refusing to remove '.' or '..' directory: skipping '{s}'\n", .{
            path,
        });
        return 1;
    }
    const full = try sh.resolve(sh.alloc(), path);
    if (options.recursive and options.root and std.mem.eql(u8, full, "/")) {
        try sh.write(2, "rm: it is dangerous to operate recursively on '/'\n" ++
            "rm: use --no-preserve-root to override this failsafe\n");
        return 1;
    }
    const info = sh.lstat(sh.alloc(), path) orelse {
        if (options.force) return 0;
        return failed(sh, path, "No such file or directory");
    };
    if (!isDir(info.meta)) {
        if (path.len > bare.len) return failed(sh, path, "Not a directory");
        return removeOne(sh, options, path, false);
    }
    if (!options.recursive) {
        if (!options.dir) return failed(sh, path, "Is a directory");
        return removeOne(sh, options, path, true);
    }
    return tree(sh, options, path);
}

/// Removes one name, a file or an empty directory, once its directory allows writes.
fn removeOne(sh: *Shell, options: Options, path: Bytes, dir: bool) Error!u8 {
    assert(path.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const bare = std.mem.trimEnd(u8, path, "/");
    const parent: Bytes = if (std.mem.findScalarLast(u8, bare, '/')) |i|
        (if (i == 0) "/" else bare[0..i])
    else
        ".";
    if (sh.stat(sh.alloc(), parent)) |up| {
        if (up.meta.mode & 0o200 == 0) return failed(sh, path, "Permission denied");
    }
    const start: u32 = if (dir) 4 else 2;
    _ = builtins.volumeOp(sh, .{ .op = .remove, .path = path, .start = start }) catch |e| {
        return failed(sh, path, reason(e));
    };
    if (options.verbose) {
        const what = if (dir) "removed directory" else "removed";
        try sh.print(1, "{s} '{s}'\n", .{ what, path });
    }
    return 0;
}

/// Whether the directory that holds `path` and every directory of its tree allow writes,
/// so one removal of the whole tree does what the walk below would.
fn writableTree(sh: *Shell, path: Bytes) Error!bool {
    assert(path.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    const bare = std.mem.trimEnd(u8, path, "/");
    const parent: Bytes = if (std.mem.findScalarLast(u8, bare, '/')) |i|
        (if (i == 0) "/" else bare[0..i])
    else
        ".";
    if (sh.stat(a, parent)) |up| if (up.meta.mode & 0o200 == 0) return false;
    var dirs: std.ArrayList(Bytes) = .empty;
    try dirs.append(a, path);
    var steps: u32 = 0;
    while (dirs.pop()) |dir| : (steps += 1) {
        if (steps >= max_entries) return false;
        const info = sh.lstat(a, dir) orelse return false;
        if (!isDir(info.meta)) continue;
        if (info.meta.mode & 0o200 == 0) return false;
        const sep: Bytes = if (std.mem.endsWith(u8, dir, "/")) "" else "/";
        for (try sh.listDir(a, dir)) |name| {
            try dirs.append(a, try a.print("{s}{s}{s}", .{ dir, sep, name }));
        }
    }
    assert(dirs.items.len == 0);
    return true;
}

/// Removes a directory tree, each directory after its children, in sorted order.
fn tree(sh: *Shell, options: Options, path: Bytes) Error!u8 {
    assert(path.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    // One request removes a tree that the walk would remove whole: the volume rewrites its
    // names once instead of once per entry. A refusal, such as a mount inside, falls back.
    if (!options.verbose and try writableTree(sh, path)) {
        const request: files.Request = .{ .op = .remove, .path = path, .start = 4, .whole = true };
        if (builtins.volumeOp(sh, request)) |_| return 0 else |_| {}
    }
    var stack: std.ArrayList(Entry) = .empty;
    try stack.append(a, .{ .path = path, .open = false });
    var status: u8 = 0;
    var steps: u32 = 0;
    while (stack.items.len > 0) : (steps += 1) {
        if (steps >= max_entries) return failed(sh, path, "Argument list too long");
        const top = &stack.items[stack.items.len - 1];
        if (top.open) {
            const entry = stack.pop().?;
            status |= try removeOne(sh, options, entry.path, true);
            continue;
        }
        const info = sh.lstat(a, top.path) orelse {
            _ = stack.pop();
            continue;
        };
        if (!isDir(info.meta)) {
            const entry = stack.pop().?;
            status |= try removeOne(sh, options, entry.path, false);
            continue;
        }
        top.open = true;
        const dir = top.path;
        const names = try sh.listDir(a, dir);
        const sep: Bytes = if (std.mem.endsWith(u8, dir, "/")) "" else "/";
        var i: u32 = @intCast(names.len);
        while (i > 0) {
            i -= 1;
            const child = try a.print("{s}{s}{s}", .{ dir, sep, names[i] });
            try stack.append(a, .{ .path = child, .open = false });
        }
    }
    assert(stack.items.len == 0);
    return status;
}

/// `rmdir [-pv] [--ignore-fail-on-non-empty] DIRECTORY...`, as GNU coreutils 9.7 removes
/// empty directories ("rmdir invocation"). `-p` removes each parent the operand names after
/// it, and a parent that fails reports GNU's "failed to remove directory" message.
pub fn rmdir(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    var parents = false;
    var verbose = false;
    var ignore = false;
    var list: std.ArrayList(Bytes) = .empty;
    var done = false;
    for (argv[1..]) |arg| {
        if (done or arg.len < 2 or arg[0] != '-') {
            try list.append(sh.alloc(), arg);
        } else if (std.mem.eql(u8, arg, "--")) {
            done = true;
        } else if (std.mem.eql(u8, arg, "--parents")) parents = true else if (std.mem.eql(
            u8,
            arg,
            "--verbose",
        )) verbose = true else if (std.mem.eql(u8, arg, "--ignore-fail-on-non-empty")) {
            ignore = true;
        } else if (arg[1] == '-') {
            try sh.print(2, "rmdir: unrecognized option '{s}'\n", .{arg});
            try sh.write(2, "Try 'rmdir --help' for more information.\n");
            return 1;
        } else for (arg[1..]) |c| switch (c) {
            'p' => parents = true,
            'v' => verbose = true,
            else => {
                try sh.print(2, "rmdir: invalid option -- '{c}'\n", .{c});
                try sh.write(2, "Try 'rmdir --help' for more information.\n");
                return 1;
            },
        };
    }
    if (list.items.len == 0) {
        try sh.write(2, "rmdir: missing operand\nTry 'rmdir --help' for more information.\n");
        return 1;
    }
    var status: u8 = 0;
    for (list.items) |path| status |= try rmdirOne(sh, path, parents, verbose, ignore);
    assert(status <= 1);
    return status;
}

fn rmdirOne(sh: *Shell, path: Bytes, parents: bool, verbose: bool, ignore: bool) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var current = std.mem.trimEnd(u8, path, "/");
    if (current.len == 0) current = path;
    var first = true;
    var steps: u32 = 0;
    while (steps < max_entries) : (steps += 1) {
        if (verbose) try sh.print(1, "rmdir: removing directory, '{s}'\n", .{current});
        _ = builtins.volumeOp(sh, .{ .op = .remove, .path = current, .start = 4 }) catch |e| {
            if (ignore and e == error.NotEmpty) return 0;
            const what = if (first) "" else "directory ";
            try sh.print(2, "rmdir: failed to remove {s}'{s}': {s}\n", .{
                what,
                current,
                reason(e),
            });
            return 1;
        };
        first = false;
        if (!parents) return 0;
        const slash = std.mem.findScalarLast(u8, current, '/') orelse return 0;
        current = std.mem.trimEnd(u8, current[0..slash], "/");
        if (current.len == 0) return 0;
    }
    return 1;
}
