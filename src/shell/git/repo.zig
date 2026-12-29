//! One repository on the volume: discovery as git's setup.c walks up from the working
//! directory, loose objects, refs and HEAD, the config file, and revision names as
//! Documentation/revisions.txt spells them.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const interp = @import("../interp.zig");
const builtins = @import("../builtins.zig");
const object = @import("object.zig");
const index = @import("index.zig");
const Shell = interp.Shell;
const Oid = object.Oid;

pub const Error = interp.Error || error{ Corrupt, Missing };

/// The most directories discovery climbs, and the most links a symbolic ref follows.
const max_depth = 256;
const max_links = 5;

pub const Repo = struct {
    sh: *Shell,
    a: Allocator,
    /// The absolute path of the `.git` directory, or of a bare repository.
    git_dir: Bytes,
    /// The absolute path of the work tree, or null in a bare repository.
    work: ?Bytes,
    /// The working directory below the work tree, with a trailing `/`, or empty.
    prefix: Bytes,
    /// `-c name=value` pairs, which override the config file.
    overrides: []const [2]Bytes = &.{},
    /// The commits of `.git/shallow`, whose parents the repository lacks.
    shallow: []const Oid = &.{},

    pub fn path(r: *const Repo, rel: Bytes) Error!Bytes {
        assert(r.git_dir.len > 0);
        assert(rel.len <= max_len);
        return r.a.print("{s}/{s}", .{ r.git_dir, rel });
    }

    /// The absolute path of a path relative to the work tree's top.
    pub fn workPath(r: *const Repo, rel: Bytes) Error!Bytes {
        assert(rel.len <= max_len);
        const top = r.work orelse return error.Missing;
        assert(top.len > 0);
        if (rel.len == 0) return top;
        if (std.mem.eql(u8, top, "/")) return r.a.print("/{s}", .{rel});
        return r.a.print("{s}/{s}", .{ top, rel });
    }

    pub fn readFile(r: *const Repo, abs: Bytes) ?Bytes {
        assert(abs.len > 0);
        assert(abs[0] == '/');
        // A directory fails to read, so the read alone answers.
        return r.sh.readFile(r.a, abs) catch null;
    }

    /// Describes a path without following a final link, or null when it is missing.
    pub fn lstat(r: *const Repo, abs: Bytes) ?@import("files").Reply {
        assert(abs.len > 0);
        assert(abs[0] == '/');
        return builtins.volumeOp(r.sh, .{ .op = .lstat, .path = abs }) catch null;
    }

    pub fn readLink(r: *const Repo, abs: Bytes) Error!?Bytes {
        assert(abs.len > 0);
        assert(abs[0] == '/');
        const reply = builtins.volumeOp(r.sh, .{ .op = .readlink, .path = abs }) catch return null;
        return try r.a.dupe(u8, reply.data);
    }

    pub fn writeFile(r: *const Repo, abs: Bytes, data: Bytes) Error!void {
        assert(abs.len > 0);
        assert(data.len <= max_len);
        if (std.fs.path.dirname(abs)) |dir| try r.mkdirs(dir);
        _ = try r.sh.fileOp(.put, abs, data);
    }

    pub fn mkdirs(r: *const Repo, abs: Bytes) Error!void {
        assert(abs.len > 0);
        assert(abs[0] == '/');
        if (r.sh.isDir(r.a, abs)) return;
        _ = builtins.volumeOp(r.sh, .{ .op = .mkdir, .path = abs, .whole = true }) catch |e|
            if (e != error.Exists) return e;
    }

    pub fn remove(r: *const Repo, abs: Bytes) void {
        assert(abs.len > 0);
        assert(abs[0] == '/');
        _ = builtins.volumeOp(r.sh, .{ .op = .remove, .path = abs, .start = 1 }) catch {};
    }

    pub fn readObject(r: *const Repo, oid: Oid) Error!object.Loose {
        assert(r.git_dir.len > 0);
        assert(r.git_dir[0] == '/');
        const h = object.hex(oid);
        const file = r.readFile(try r.a.print("{s}/objects/{s}/{s}", .{
            r.git_dir, h[0..2], h[2..],
        })) orelse return error.Missing;
        return object.inflate(r.a, file) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Corrupt => error.Corrupt,
        };
    }

    pub fn hasObject(r: *const Repo, oid: Oid) bool {
        assert(r.git_dir.len > 0);
        const h = object.hex(oid);
        assert(h.len == 40);
        const p = r.a.print("{s}/objects/{s}/{s}", .{ r.git_dir, h[0..2], h[2..] }) catch
            return false;
        return r.sh.exists(r.a, p);
    }

    pub fn writeObject(r: *const Repo, kind: object.Kind, data: Bytes) Error!Oid {
        assert(r.git_dir.len > 0);
        assert(data.len <= object.max_object);
        const oid = object.name(kind, data);
        if (r.hasObject(oid)) return oid;
        const h = object.hex(oid);
        const file = try object.deflate(r.a, kind, data);
        try r.writeFile(try r.a.print("{s}/objects/{s}/{s}", .{
            r.git_dir, h[0..2], h[2..],
        }), file);
        return oid;
    }

    /// Reads an object of a known kind.
    pub fn read(r: *const Repo, oid: Oid, kind: object.Kind) Error!Bytes {
        assert(r.git_dir.len > 0);
        const o = try r.readObject(oid);
        if (o.kind != kind) return error.Corrupt;
        assert(o.kind == kind);
        return o.data;
    }

    pub fn commit(r: *const Repo, oid: Oid) Error!object.Commit {
        assert(r.git_dir.len > 0);
        const data = try r.read(oid, .commit);
        assert(data.len <= object.max_object);
        var found = object.parseCommit(r.a, data) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Corrupt => error.Corrupt,
        };
        for (r.shallow) |end| if (std.mem.eql(u8, &end, &oid)) {
            found.parents = &.{};
        };
        return found;
    }

    pub fn tree(r: *const Repo, oid: Oid) Error![]object.Entry {
        assert(r.git_dir.len > 0);
        const data = try r.read(oid, .tree);
        assert(data.len <= object.max_object);
        return object.parseTree(r.a, data) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Corrupt => error.Corrupt,
        };
    }

    /// The target of a symbolic ref such as HEAD, or null when it holds a name.
    pub fn symbolic(r: *const Repo, ref: Bytes) ?Bytes {
        assert(ref.len > 0);
        assert(r.git_dir.len > 0);
        const text = r.readFile(r.path(ref) catch return null) orelse return null;
        const line = std.mem.trimEnd(u8, text, "\n");
        if (!std.mem.startsWith(u8, line, "ref: ")) return null;
        return line[5..];
    }

    /// Follows a ref to the object it names. A ref without an object is null.
    pub fn resolveRef(r: *const Repo, ref: Bytes) ?Oid {
        assert(ref.len <= max_len);
        assert(ref.len > 0);
        var name = ref;
        for (0..max_links) |_| {
            const text = r.readFile(r.path(name) catch return null) orelse
                return r.packedRef(name);
            const line = std.mem.trimEnd(u8, text, "\n");
            if (!std.mem.startsWith(u8, line, "ref: ")) return object.parseHex(line);
            name = line[5..];
        }
        return null;
    }

    fn packedRef(r: *const Repo, ref: Bytes) ?Oid {
        assert(ref.len <= max_len);
        assert(ref.len > 0);
        const text = r.readFile(r.path("packed-refs") catch return null) orelse return null;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            if (line.len < 42 or line[0] == '#' or line[0] == '^') continue;
            if (std.mem.eql(u8, line[41..], ref)) return object.parseHex(line[0..40]);
        }
        return null;
    }

    pub fn updateRef(r: *const Repo, ref: Bytes, oid: Oid) Error!void {
        assert(ref.len > 0);
        assert(r.git_dir.len > 0);
        try r.writeFile(try r.path(ref), try r.a.print("{s}\n", .{&object.hex(oid)}));
    }

    /// The branch HEAD names, such as `refs/heads/main`, or null when HEAD is detached.
    pub fn headRef(r: *const Repo) ?Bytes {
        assert(r.git_dir.len > 0);
        const target = r.symbolic("HEAD") orelse return null;
        assert(target.len > 0);
        return target;
    }

    pub fn head(r: *const Repo) ?Oid {
        assert(r.git_dir.len > 0);
        assert(r.git_dir[0] == '/');
        return r.resolveRef("HEAD");
    }

    /// Moves HEAD's branch, or HEAD itself when detached, to `oid`.
    pub fn advance(r: *const Repo, oid: Oid) Error!void {
        assert(r.git_dir.len > 0);
        const ref = r.headRef() orelse "HEAD";
        assert(ref.len > 0);
        try r.updateRef(ref, oid);
    }

    pub fn readIndex(r: *const Repo) Error![]index.Entry {
        assert(r.git_dir.len > 0);
        assert(r.git_dir[0] == '/');
        const data = r.readFile(try r.path("index")) orelse return &.{};
        return index.parse(r.a, data) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Corrupt => error.Corrupt,
        };
    }

    pub fn writeIndex(r: *const Repo, entries: []index.Entry) Error!void {
        assert(r.git_dir.len > 0);
        assert(entries.len <= index.max_entries);
        try r.writeFile(try r.path("index"), try index.encode(r.a, entries));
    }

    /// A config value by its dotted name, `-c` first, then the repository's file.
    pub fn config(r: *const Repo, key: Bytes) ?Bytes {
        assert(key.len <= max_len);
        assert(key.len > 0);
        var i = r.overrides.len;
        while (i > 0) {
            i -= 1;
            if (std.ascii.eqlIgnoreCase(r.overrides[i][0], key)) return r.overrides[i][1];
        }
        const text = r.readFile(r.path("config") catch return null) orelse return null;
        return configValue(r.a, text, key);
    }

    /// Sets a config value, adding its section when the file lacks it.
    pub fn setConfig(r: *const Repo, key: Bytes, value: Bytes) Error!void {
        assert(key.len > 0);
        assert(value.len <= max_len);
        const text = r.readFile(try r.path("config")) orelse "";
        const dot = std.mem.findScalarLast(u8, key, '.') orelse return error.Missing;
        const section = try sectionHeader(r.a, key[0..dot]);
        const line = try r.a.print("\t{s} = {s}\n", .{ key[dot + 1 ..], value });
        var out: std.ArrayList(u8) = .empty;
        if (std.mem.find(u8, text, section)) |at| {
            const end = at + section.len;
            try out.appendSlice(r.a, text[0..end]);
            try out.appendSlice(r.a, line);
            try out.appendSlice(r.a, text[end..]);
        } else {
            try out.appendSlice(r.a, text);
            try out.appendSlice(r.a, section);
            try out.appendSlice(r.a, line);
        }
        try r.writeFile(try r.path("config"), out.items);
    }
};

/// `[remote "origin"]` for `remote.origin`, and `[core]` for `core`, with its newline.
fn sectionHeader(a: Allocator, name: Bytes) Allocator.Error![]u8 {
    assert(name.len > 0);
    const dot = std.mem.findScalar(u8, name, '.') orelse return a.print("[{s}]\n", .{name});
    assert(dot < name.len);
    return a.print("[{s} \"{s}\"]\n", .{ name[0..dot], name[dot + 1 ..] });
}

/// Reads one value of a config file. The last line that sets the key wins.
pub fn configValue(a: Allocator, text: Bytes, key: Bytes) ?Bytes {
    assert(text.len <= max_len);
    assert(key.len > 0);
    var section: Bytes = "";
    var found: ?Bytes = null;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        if (line[0] == '[') {
            section = sectionName(a, line) orelse "";
            continue;
        }
        const eq = std.mem.findScalar(u8, line, '=');
        const name = std.mem.trim(u8, if (eq) |e| line[0..e] else line, " \t");
        const value = if (eq) |e| std.mem.trim(u8, line[e + 1 ..], " \t") else "true";
        const full = a.print("{s}.{s}", .{ section, name }) catch return found;
        if (sameKey(full, key)) found = unquote(value);
    }
    return found;
}

/// Section and variable names compare without case. A subsection keeps its case.
fn sameKey(x: Bytes, y: Bytes) bool {
    assert(x.len <= max_len);
    assert(y.len <= max_len);
    if (x.len != y.len) return false;
    const first = std.mem.findScalar(u8, x, '.') orelse return std.ascii.eqlIgnoreCase(x, y);
    const last = std.mem.findScalarLast(u8, x, '.').?;
    if (!std.ascii.eqlIgnoreCase(x[0..first], y[0..first])) return false;
    if (!std.mem.eql(u8, x[first..last], y[first..last])) return false;
    return std.ascii.eqlIgnoreCase(x[last..], y[last..]);
}

fn unquote(value: Bytes) Bytes {
    assert(value.len <= max_len);
    if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"')
        return value[1 .. value.len - 1];
    return value;
}

fn sectionName(a: Allocator, line: Bytes) ?Bytes {
    assert(line.len > 0);
    assert(line[0] == '[');
    const close = std.mem.findScalarLast(u8, line, ']') orelse return null;
    const inner = line[1..close];
    const space = std.mem.findScalar(u8, inner, ' ') orelse return inner;
    const sub = std.mem.trim(u8, inner[space + 1 ..], " \"");
    return a.print("{s}.{s}", .{ inner[0..space], sub }) catch null;
}

/// Finds the repository that holds `start`, as git's setup.c climbs from the working
/// directory: a `.git` directory beside the path, or a bare repository at the path.
pub fn discover(sh: *Shell, a: Allocator, start: Bytes) Error!?Repo {
    assert(start.len > 0);
    assert(start[0] == '/');
    const ceilings = ceilingDirs(sh);
    var dir = start;
    for (0..max_depth) |_| {
        const dot = if (std.mem.eql(u8, dir, "/")) "/.git" else try a.print("{s}/.git", .{dir});
        if (sh.isDir(a, dot) and isGitDir(sh, a, dot)) {
            const skip = if (dir.len == 1) 1 else dir.len + 1;
            const rel = if (dir.len == start.len) "" else start[skip..];
            const prefix = if (rel.len == 0) "" else try a.print("{s}/", .{rel});
            return try withShallow(
                .{ .sh = sh, .a = a, .git_dir = dot, .work = dir, .prefix = prefix },
            );
        }
        if (isGitDir(sh, a, dir)) {
            return try withShallow(
                .{ .sh = sh, .a = a, .git_dir = dir, .work = null, .prefix = "" },
            );
        }
        if (std.mem.eql(u8, dir, "/")) return null;
        const parent = std.fs.path.dirname(dir) orelse "/";
        if (isCeiling(ceilings, parent)) return null;
        dir = parent;
    }
    return null;
}

fn withShallow(found: Repo) Error!Repo {
    assert(found.git_dir.len > 0);
    assert(found.shallow.len == 0);
    var r = found;
    const text = r.readFile(try r.path("shallow")) orelse return r;
    var list: std.ArrayList(Oid) = .empty;
    var it = std.mem.tokenizeScalar(u8, text, '\n');
    while (it.next()) |line| try list.append(r.a, object.parseHex(line) orelse return error.Corrupt);
    r.shallow = list.items;
    return r;
}

fn ceilingDirs(sh: *Shell) Bytes {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    return sh.scalar("GIT_CEILING_DIRECTORIES") orelse "";
}

fn isCeiling(list: Bytes, dir: Bytes) bool {
    assert(list.len <= max_len);
    assert(dir.len > 0);
    var it = std.mem.splitScalar(u8, list, ':');
    while (it.next()) |c| {
        if (std.mem.eql(u8, std.mem.trimEnd(u8, c, "/"), std.mem.trimEnd(u8, dir, "/")))
            return c.len > 0;
    }
    return false;
}

fn isGitDir(sh: *Shell, a: Allocator, dir: Bytes) bool {
    assert(dir.len > 0);
    assert(dir[0] == '/');
    const sep = if (std.mem.eql(u8, dir, "/")) "" else "/";
    const head = a.print("{s}{s}HEAD", .{ dir, sep }) catch return false;
    const objects = a.print("{s}{s}objects", .{ dir, sep }) catch return false;
    return sh.exists(a, head) and !sh.isDir(a, head) and sh.isDir(a, objects);
}
