//! The table of command paths `hash` reports and sets, and the `hash` builtin. bash 5.3
//! Reference Manual, section 4.1, and bash's `hashlib.c` for the order and the formats.
//!
//! A PATH search that finds a program records it with a hit, and a later run of the name
//! takes the recorded path. The table belongs to the shell's state, so a subshell copies it,
//! and an assignment to PATH empties it.
const std = @import("std");
const assert = std.debug.assert;
const interp = @import("interp.zig");
const builtins = @import("builtins.zig");
const expand = @import("expand.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;

/// The most names the table holds. A new name past it replaces nothing and is not kept.
pub const max_entries = 1024;

/// A recorded path. `dot` marks a path found after a PATH entry naming the working directory,
/// bash's HASH_CHKDOT, so a later run checks `./name` first.
const Entry = struct { name: []u8, path: []u8, hits: u32, dot: bool = false };

/// The recorded paths, in the order the names entered the table. `hash -p` records any name for
/// any path, and either may be empty.
pub const Table = struct {
    items: std.ArrayList(Entry) = .empty,

    pub fn clone(t: *const Table, gpa: Allocator) Error!Table {
        assert(t.items.items.len <= max_entries);
        var out: Table = .{};
        errdefer out.deinit(gpa);
        for (t.items.items) |e| {
            try out.put(gpa, e.name, e.path, e.hits);
            out.items.items[out.items.items.len - 1].dot = e.dot;
        }
        assert(out.items.items.len == t.items.items.len);
        return out;
    }

    pub fn deinit(t: *Table, gpa: Allocator) void {
        assert(t.items.items.len <= max_entries);
        t.clear(gpa);
        assert(t.items.items.len == 0);
        t.items.deinit(gpa);
        t.* = undefined;
    }

    pub fn clear(t: *Table, gpa: Allocator) void {
        assert(t.items.items.len <= max_entries);
        for (t.items.items) |e| {
            gpa.free(e.name);
            gpa.free(e.path);
        }
        t.items.clearRetainingCapacity();
        assert(t.items.items.len == 0);
    }

    pub fn get(t: *Table, name: Bytes) ?*Entry {
        assert(t.items.items.len <= max_entries);
        assert(name.len <= std.math.maxInt(u32));
        for (t.items.items) |*e| {
            if (std.mem.eql(u8, e.name, name)) return e;
        }
        return null;
    }

    /// Records `path` for `name` with `hits`, keeping the name's place when it has one.
    pub fn put(t: *Table, gpa: Allocator, name: Bytes, path: Bytes, hits: u32) Error!void {
        assert(name.len <= std.math.maxInt(u32));
        assert(t.items.items.len <= max_entries);
        const copy = try gpa.dupe(u8, path);
        errdefer gpa.free(copy);
        if (t.get(name)) |e| {
            gpa.free(e.path);
            e.path = copy;
            e.hits = hits;
            return;
        }
        if (t.items.items.len >= max_entries) return gpa.free(copy);
        const key = try gpa.dupe(u8, name);
        errdefer gpa.free(key);
        try t.items.append(gpa, .{ .name = key, .path = copy, .hits = hits });
    }

    pub fn remove(t: *Table, gpa: Allocator, name: Bytes) bool {
        assert(name.len <= std.math.maxInt(u32));
        assert(t.items.items.len <= max_entries);
        for (t.items.items, 0..) |e, i| {
            if (!std.mem.eql(u8, e.name, name)) continue;
            gpa.free(e.name);
            gpa.free(e.path);
            _ = t.items.orderedRemove(i);
            return true;
        }
        return false;
    }
};

/// Counts a run of `name` that a PATH search found.
pub fn record(sh: *Shell, name: Bytes, found: Shell.Found) Error!void {
    assert(name.len > 0);
    assert(found.path.len > 0);
    if (!sh.env.options.hashall) return;
    const t = &sh.env.hashed;
    const hits: u32 = if (t.get(name)) |e| e.hits + 1 else 1;
    try t.put(sh.gpa, name, found.path, hits);
    if (t.get(name)) |e| e.dot = found.dot;
}

fn executable(sh: *Shell, path: Bytes) bool {
    assert(path.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const st = sh.stat(sh.alloc(), path) orelse return false;
    return !st.whole and st.meta.mode & 0o111 != 0;
}

/// The path a hashed name runs by, as bash's phash_search finds it. A relative path, or one
/// found after the working directory in PATH, runs as `./PATH` or `./NAME` when that file
/// is executable. Returns null when the name must be searched for again.
pub fn search(sh: *Shell, name: Bytes) Error!?Bytes {
    assert(name.len <= std.math.maxInt(u32));
    assert(sh.env.hashed.items.items.len <= max_entries);
    const e = sh.env.hashed.get(name) orelse return null;
    const relative = e.path.len == 0 or e.path[0] != '/';
    if (!e.dot and !relative) return e.path;
    const tail = if (relative) e.path else name;
    const dotted = if (std.mem.startsWith(u8, tail, "./")) tail else try sh.alloc().print(
        "./{s}",
        .{tail},
    );
    if (executable(sh, dotted)) return dotted;
    if (e.path.len == 0 or e.path[0] != '.') return e.path;
    const slash = std.mem.findScalarLast(u8, e.path, '/') orelse return e.path;
    return if (sh.sameDir(e.path[0..slash])) null else e.path;
}

fn fail(sh: *Shell, comptime fmt: Bytes, args: anytype) void {
    assert(fmt.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const message = sh.alloc().print(fmt, args) catch return;
    sh.report("hash: {s}", .{message});
}

const Options = struct {
    reset: bool = false,
    path: ?Bytes = null,
    delete: bool = false,
    show: bool = false,
    reuse: bool = false,
    names: []const Bytes = &.{},
};

fn parse(sh: *Shell, argv: []const Bytes) ?Options {
    assert(argv.len > 0);
    var o: Options = .{};
    var i: u32 = 1;
    while (i < argv.len and argv[i].len > 1 and argv[i][0] == '-') : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--")) {
            i += 1;
            break;
        }
        for (arg[1..], 1..) |c, k| switch (c) {
            'r' => o.reset = true,
            'd' => o.delete = true,
            't' => o.show = true,
            'l' => o.reuse = true,
            'p' => {
                if (k + 1 < arg.len) {
                    o.path = arg[k + 1 ..];
                } else if (i + 1 < argv.len) {
                    i += 1;
                    o.path = argv[i];
                } else {
                    fail(sh, "-p: option requires an argument", .{});
                    return null;
                }
                break;
            },
            else => {
                fail(sh, "-{c}: invalid option", .{c});
                sh.write(2, "hash: usage: hash [-lr] [-p pathname] [-dt] [name ...]\n") catch {};
                return null;
            },
        };
    }
    o.names = argv[i..];
    assert(o.names.len < argv.len);
    return o;
}

/// The `hash` builtin.
pub fn hash(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(index < sh.frames.items.len);
    assert(argv.len > 0);
    const o = parse(sh, argv) orelse return 2;
    const t = &sh.env.hashed;
    if (o.reset) t.clear(sh.gpa);
    if (o.names.len == 0) {
        if (o.show) {
            fail(sh, "-t: option requires an argument", .{});
            return 1;
        }
        if (o.reset or o.path != null) return 0;
        return try list(sh, o.reuse);
    }
    var status: u8 = 0;
    for (o.names) |name| {
        if (o.path) |path| {
            if (path.len > 0 and sh.isDir(sh.alloc(), path)) {
                fail(sh, "{s}: Is a directory", .{path});
                status = 1;
                continue;
            }
            try t.put(sh.gpa, name, path, 0);
        } else if (o.delete) {
            if (!t.remove(sh.gpa, name)) {
                fail(sh, "{s}: not found", .{name});
                status = 1;
            }
        } else if (o.show) {
            const e = t.get(name) orelse {
                fail(sh, "{s}: not found", .{name});
                status = 1;
                continue;
            };
            try show(sh, e, (try search(sh, name)) orelse e.path, .{
                .reuse = o.reuse,
                .named = o.names.len > 1,
            });
        } else if (!try learn(sh, name)) status = 1;
    }
    return status;
}

const Show = struct { reuse: bool, named: bool };

fn show(sh: *Shell, e: *const Entry, path: Bytes, options: Show) Error!void {
    assert(e.name.len <= std.math.maxInt(u32));
    assert(path.len <= std.math.maxInt(u32));
    // bash quotes the path in the full listing, not for `-t -l`.
    if (options.reuse) return sh.print(1, "builtin hash -p {s} {s}\n", .{ path, e.name });
    if (options.named) return sh.print(1, "{s}\t{s}\n", .{ e.name, path });
    try sh.print(1, "{s}\n", .{path});
}

/// Looks a name up in PATH and records it with no hits. A name with a slash is a path.
fn learn(sh: *Shell, name: Bytes) Error!bool {
    assert(sh.frames.items.len <= interp.max_frames);
    if (name.len == 0) {
        fail(sh, ": not found", .{});
        return false;
    }
    if (std.mem.indexOfScalar(u8, name, '/') != null) return true;
    if (builtins.isBuiltin(name)) return true;
    if (sh.env.functions.contains(name)) return true;
    _ = sh.env.hashed.remove(sh.gpa, name);
    const a = sh.alloc();
    const found = try sh.lookPath(a, name) orelse return missing(sh, name);
    if (found.script) {
        const st = sh.stat(a, found.path) orelse return missing(sh, name);
        if (st.meta.mode & 0o111 == 0) return missing(sh, name);
    }
    try sh.env.hashed.put(sh.gpa, name, found.path, 0);
    if (sh.env.hashed.get(name)) |e| e.dot = found.dot;
    assert(found.path.len > 0);
    return true;
}

/// Quotes a path that holds a shell metacharacter, as bash's `sh_contains_shell_metas` decides.
fn reusable(a: Allocator, path: Bytes) Error!Bytes {
    assert(path.len <= std.math.maxInt(u32));
    const metas = " \t\n'\"\\|&;()<>!{}*[?]^$`~#";
    if (std.mem.findAny(u8, path, metas) == null) return path;
    return expand.quote(a, path);
}

fn missing(sh: *Shell, name: Bytes) bool {
    assert(name.len > 0);
    assert(sh.env.hashed.get(name) == null);
    fail(sh, "{s}: not found", .{name});
    return false;
}

fn list(sh: *Shell, reuse: bool) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    const items = sh.env.hashed.items.items;
    if (items.len == 0) {
        try sh.write(1, "hash: hash table empty\n");
        return 0;
    }
    if (!reuse) try sh.write(1, "hits\tcommand\n");
    for (items) |e| {
        if (reuse) {
            const path = try reusable(sh.alloc(), e.path);
            try sh.print(1, "builtin hash -p {s} {s}\n", .{ path, e.name });
        } else try sh.print(1, "{d: >4}\t{s}\n", .{ e.hits, e.path });
    }
    assert(items.len <= max_entries);
    return 0;
}
