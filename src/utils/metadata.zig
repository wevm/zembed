//! SH-020. Private node edits and listings, not host filesystem operations.
//! Compare nano 3bd6e6f9 crates/patches/psh/crates/psh-utils/src/{tree,fd,mktemp,
//! mkdir,rmdir,chmod,ln,readlink}. No link traversal, locale, clock or implicit grants.
const std = @import("std");
const c = @import("context.zig");
const Node = @import("node.zig").Node;
const assert = std.debug.assert;
const mem = std.mem;
const Bytes = []const u8;
const max_path = 4096;
const max_depth = 64;

pub const names = [_]Bytes{ "chmod", "fd", "ln", "mkdir", "mktemp", "readlink", "rmdir", "tree" };

fn eq(a: Bytes, b: Bytes) bool {
    return mem.eql(u8, a, b);
}

fn valid(path: Bytes) bool {
    if (path.len == 0 or path.len > max_path or path[0] == '-') return false;
    if (mem.findScalar(u8, path, 0) != null) return false;
    var parts = mem.splitScalar(u8, path, '/');
    var depth: u32 = 0;
    while (parts.next()) |part| {
        if (part.len == 0 or eq(part, ".") or eq(part, "..")) return false;
        depth += 1;
        if (depth > max_depth) return false;
    }
    assert(depth > 0);
    assert(depth <= max_depth);
    return true;
}

fn mode(arg: Bytes) ?u12 {
    if (arg.len != 3 and arg.len != 4) return null;
    if (mem.findNone(u8, arg, "01234567") != null) return null;
    return std.fmt.parseInt(u12, arg, 8) catch null;
}

pub fn accepts(name: Bytes, args: c.Args) bool {
    if (args.len > 3) return false;
    for (args) |arg| if (arg.len > max_path or mem.findScalar(u8, arg, 0) != null) return false;
    if (eq(name, "tree")) {
        return args.len == 0 or (args.len == 1 and (eq(args[0], ".") or valid(args[0])));
    }
    if (eq(name, "fd")) {
        if (args.len == 0) return true;
        if (args.len != 1 or mem.startsWith(u8, args[0], "-")) return false;
        for (args[0]) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-')
            return false;
        return true;
    }
    if (args.len == 0) return false;
    const path = args[args.len - 1];
    if (!valid(path)) return false;
    if (eq(name, "mkdir") or eq(name, "rmdir")) return args.len == 1;
    if (eq(name, "chmod")) return args.len == 2 and mode(args[0]) != null;
    if (eq(name, "readlink")) return args.len == 1 or (args.len == 2 and eq(args[0], "-n"));
    if (eq(name, "ln")) {
        return args.len == 3 and eq(args[0], "-s") and args[1].len > 0 and args[1][0] != '-';
    }
    if (eq(name, "mktemp")) {
        return (args.len == 1 or (args.len == 2 and eq(args[0], "-d"))) and
            mem.endsWith(u8, path, "XXX");
    }
    return false;
}

fn lookup(nodes: []const Node, path: Bytes) c.Error!Node {
    for (nodes) |node| if (eq(node.name, path)) return node;
    return error.Denied;
}

fn check(nodes: []const Node) c.Error!void {
    if (nodes.len > 1024) return error.Limit;
    for (nodes, 0..) |node, i| {
        if (!valid(node.name) and !eq(node.name, ".")) return error.Denied;
        for (nodes[0..i]) |prior| {
            if (eq(prior.name, node.name) or prior.state == node.state) return error.Denied;
        }
        if (node.state.kind == .symlink) {
            const len = node.state.link_len;
            if (len > node.link.len or len > max_path) return error.Limit;
            if (len == 0 or mem.findScalar(u8, node.link[0..len], 0) != null) return error.Denied;
        }
        if (node.state.kind != .absent) try checkParent(nodes, node.name);
    }
}

fn checkParent(nodes: []const Node, path: Bytes) c.Error!void {
    const slash = mem.findScalarLast(u8, path, '/') orelse return;
    assert(slash > 0);
    assert(slash + 1 < path.len);
    const parent = try lookup(nodes, path[0..slash]);
    if (parent.state.kind != .directory) return error.Denied;
}

fn basename(path: Bytes) Bytes {
    assert(path.len > 0);
    assert(path[path.len - 1] != '/');
    const slash = mem.findScalarLast(u8, path, '/') orelse return path;
    return path[slash + 1 ..];
}

fn below(path: Bytes, root: Bytes) bool {
    assert(path.len > 0);
    assert(root.len > 0);
    if (eq(root, ".")) return !eq(path, ".");
    return path.len > root.len and path[root.len] == '/' and mem.startsWith(u8, path, root);
}

fn emit(out: *std.Io.Writer, text: Bytes, newline: bool) c.Error!void {
    const space = out.buffer.len - out.end;
    if (space < text.len or (newline and space == text.len)) return error.Limit;
    assert(space >= text.len);
    try out.writeAll(text);
    if (newline) try out.writeByte('\n');
    assert(out.end <= out.buffer.len);
}

fn temporary(ctx: c.Context, template: Bytes) c.Error!u8 {
    const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
    var buf: [max_path]u8 = undefined;
    const path = buf[0..template.len];
    const prefix = mem.trimEnd(u8, template, "X");
    assert(template.len - prefix.len >= 3);
    assert(path.len <= max_path);
    if (ctx.entropy.len < path.len - prefix.len) return error.Denied;
    @memcpy(path[0..prefix.len], prefix);
    for (path[prefix.len..], 0..) |*ch, i| ch.* = alphabet[ctx.entropy[i] % alphabet.len];
    const node = try lookup(ctx.nodes, path);
    if (!node.writable) return error.Denied;
    if (node.state.kind != .absent) return 1;
    try checkParent(ctx.nodes, path);
    if (ctx.args.len == 2) {
        try emit(ctx.out, path, true);
        node.state.* = .{ .kind = .directory, .mode = 0o700 };
    } else {
        if (ctx.targets.len > 1024) return error.Limit;
        var length: ?*?u32 = null;
        for (ctx.targets) |target| {
            if (!eq(target.name, path)) continue;
            if (length != null) return error.Denied;
            length = target.length;
        }
        const slot = length orelse return error.Denied;
        if (slot.* != null) return 1;
        try emit(ctx.out, path, true);
        slot.* = 0;
        node.state.* = .{ .kind = .file, .mode = 0o600 };
    }
    return 0;
}

pub fn run(name: Bytes, ctx: c.Context) c.Error!u8 {
    const args = ctx.args;
    if (!accepts(name, args)) return error.Unsupported;
    try check(ctx.nodes);
    if (eq(name, "tree") or eq(name, "fd")) return list(ctx, eq(name, "tree"));
    assert(args.len > 0);
    const path = args[args.len - 1];
    if (eq(name, "mktemp")) return temporary(ctx, path);
    const node = try lookup(ctx.nodes, path);
    const state = node.state;
    if (eq(name, "readlink")) {
        if (state.kind != .symlink) return 1;
        try emit(ctx.out, node.link[0..state.link_len], args.len == 1);
        return 0;
    }
    if (!node.writable) return error.Denied;
    if (eq(name, "chmod")) {
        if (state.kind != .directory and state.kind != .file) return 1;
        state.mode = mode(args[0]).?;
    } else if (eq(name, "rmdir")) {
        if (state.kind != .directory) return 1;
        for (ctx.nodes) |child| {
            if (child.state.kind != .absent and below(child.name, path)) return 1;
        }
        state.* = .{};
    } else {
        if (state.kind != .absent) return 1;
        try checkParent(ctx.nodes, path);
        if (eq(name, "mkdir")) {
            state.* = .{ .kind = .directory, .mode = 0o755 };
        } else {
            assert(eq(name, "ln"));
            const target = args[1];
            if (target.len > node.link.len) return error.Limit;
            @memcpy(node.link[0..target.len], target);
            state.* = .{ .kind = .symlink, .mode = 0o777, .link_len = @intCast(target.len) };
        }
    }
    return 0;
}

fn less(tree: bool, a: *const Node, b: *const Node) bool {
    if (!tree) return mem.lessThan(u8, a.name, b.name);
    // Sort separators before every name byte to keep each subtree contiguous.
    const n = @min(a.name.len, b.name.len);
    for (a.name[0..n], b.name[0..n]) |x, y| {
        if (x == y) continue;
        if (x == '/') return true;
        if (y == '/') return false;
        return x < y;
    }
    return a.name.len < b.name.len;
}

fn list(ctx: c.Context, tree: bool) c.Error!u8 {
    const arg = if (ctx.args.len == 0) "" else ctx.args[0];
    const root = if (tree and arg.len > 0) arg else ".";
    if ((try lookup(ctx.nodes, root)).state.kind != .directory) return 1;
    const rows = try ctx.allocator.alloc(*const Node, ctx.nodes.len);
    var count: u32 = 0;
    const sensitive = for (arg) |ch| {
        if (std.ascii.isUpper(ch)) break true;
    } else false;
    for (ctx.nodes) |*node| {
        if (node.state.kind == .absent or !below(node.name, root)) continue;
        const relative = if (eq(root, ".")) node.name else node.name[root.len + 1 ..];
        assert(relative.len > 0);
        if (relative[0] == '.' or mem.find(u8, relative, "/.") != null) continue;
        if (!tree and arg.len != 0) {
            const base = basename(relative);
            if (sensitive) {
                if (mem.find(u8, base, arg) == null) continue;
            } else if (std.ascii.findIgnoreCase(base, arg) == null) continue;
        }
        rows[count] = node;
        count += 1;
    }
    assert(count <= rows.len);
    mem.sort(*const Node, rows[0..count], tree, less);
    var buf: [128]u8 = undefined;
    var counter = std.Io.Writer.Discarding.init(&buf);
    for ([_]*std.Io.Writer{ &counter.writer, ctx.out }) |out| {
        if (counter.fullCount() > ctx.out.buffer.len - ctx.out.end) return error.Limit;
        if (tree) {
            try draw(out, root, rows[0..count]);
        } else for (rows[0..count]) |row| {
            try out.writeAll(row.name);
            if (row.state.kind == .directory) try out.writeByte('/');
            try out.writeByte('\n');
        }
    }
    return 0;
}

fn label(out: *std.Io.Writer, text: Bytes) c.Error!void {
    for (text) |ch| switch (ch) {
        ' ' => try out.writeAll("\\ "),
        0x21...0x7e => try out.writeByte(ch),
        else => try out.print("\\{o:0>3}", .{ch}),
    };
}

fn draw(out: *std.Io.Writer, root: Bytes, rows: []const *const Node) c.Error!void {
    try label(out, root);
    try out.writeByte('\n');
    var dirs: u32 = 1;
    var files: u32 = 0;
    var stack: [max_depth]struct { end: u32, last: bool } = undefined;
    var depth: u32 = 0;
    for (rows, 0..) |node, i| {
        while (depth > 0 and stack[depth - 1].end == i) depth -= 1;
        const stop = if (depth == 0) rows.len else stack[depth - 1].end;
        assert(i < stop);
        var end: u32 = @intCast(i + 1);
        while (end < stop and below(rows[end].name, node.name)) end += 1;
        const last = end == stop;
        for (stack[0..depth]) |level| try out.writeAll(if (level.last) "    " else "|   ");
        try out.writeAll(if (last) "`-- " else "|-- ");
        try label(out, basename(node.name));
        if (node.state.kind == .symlink) {
            try out.writeAll(" -> ");
            try label(out, node.link[0..node.state.link_len]);
        }
        try out.writeByte('\n');
        if (node.state.kind == .directory) {
            dirs += 1;
            assert(depth < stack.len);
            stack[depth] = .{ .end = end, .last = last };
            depth += 1;
        } else files += 1;
    }
    assert(dirs + files == rows.len + 1);
    try out.print("\n{d} {s}, {d} {s}\n", .{
        dirs,  if (dirs == 1) "directory" else "directories",
        files, if (files == 1) "file" else "files",
    });
}
