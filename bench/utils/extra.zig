//! Supply bounded snapshots to direct registry calls and commit their edits in the fixture cwd.
const std = @import("std");
const utils = @import("utils");
const Bytes = []const u8;
const assert = std.debug.assert;
const cwd = std.Io.Dir.cwd();

fn eq(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

fn listing(io: std.Io, gpa: std.mem.Allocator, name: Bytes, options: utils.Options) !utils.Result {
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const arena = pool.allocator();
    var dir = try cwd.openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    var nodes: [64]utils.Node = undefined;
    var states: [nodes.len]utils.Node.State = undefined;
    states[0] = .{ .kind = .directory };
    nodes[0] = .{ .name = ".", .state = &states[0] };
    var count: u32 = 1;
    while (try walker.next(io)) |entry| {
        if (count == nodes.len) return error.Limit;
        states[count] = .{ .kind = switch (entry.kind) {
            .directory => .directory,
            .file => .file,
            else => return error.UnexpectedKind,
        } };
        nodes[count] = .{ .name = try arena.dupe(u8, entry.path), .state = &states[count] };
        count += 1;
    }
    assert(count > 0);
    assert(count <= nodes.len);
    var call = options;
    call.nodes = nodes[0..count];
    return utils.run(name, call);
}

fn metadata(io: std.Io, name: Bytes, options: utils.Options) !utils.Result {
    var link: [4096]u8 = undefined;
    var state: utils.Node.State = .{};
    var node: utils.Node = .{ .name = "item", .state = &state, .writable = true, .link = &link };
    var call = options;
    var suffix: [6]u8 = undefined;
    var path: ["work.".len + suffix.len]u8 = undefined;
    if (eq(name, "mktemp")) {
        // The grant must name the exact candidate that metadata.temporary will request.
        const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
        try io.randomSecure(&suffix);
        call.entropy = &suffix;
        @memcpy(path[0..5], "work.");
        for (suffix, path[5..]) |byte, *ch| ch.* = alphabet[byte % alphabet.len];
        node.name = &path;
    } else if (eq(name, "readlink")) {
        const len = try cwd.readLink(io, node.name, &link);
        state = .{ .kind = .symlink, .link_len = @intCast(len) };
        node.writable = false;
    } else if (eq(name, "chmod") or eq(name, "rmdir")) {
        const stat = try cwd.statFile(io, node.name, .{ .follow_symlinks = false });
        state.kind = switch (stat.kind) {
            .directory => .directory,
            .file => .file,
            else => return error.UnexpectedKind,
        };
        state.mode = @truncate(stat.permissions.toMode());
    }
    call.nodes = &.{node};
    const before = state;
    const result = try utils.run(name, call);
    if (result.status != 0 or !node.writable) return result;
    switch (state.kind) {
        .absent => {
            assert(before.kind == .directory);
            try cwd.deleteDir(io, node.name);
        },
        .directory => {
            assert(before.kind == .absent);
            try cwd.createDir(io, node.name, .fromMode(state.mode));
        },
        .symlink => {
            assert(state.link_len <= link.len);
            try cwd.symLink(io, link[0..state.link_len], node.name, .{});
        },
        .file => {
            assert(before.kind == .file);
            const file = try cwd.openFile(io, node.name, .{});
            defer file.close(io);
            try file.setPermissions(io, .fromMode(state.mode));
        },
    }
    return result;
}

fn patch(io: std.Io, options: utils.Options) !utils.Result {
    var source: [16384]u8 = undefined;
    var target: [16384]u8 = undefined;
    const data = try cwd.readFile(io, "item", &source);
    assert(data.len <= target.len);
    @memcpy(target[0..data.len], data);
    var length: ?u32 = @intCast(data.len);
    var call = options;
    call.files = &.{.{ .name = "item", .value = data }};
    call.targets = &.{.{ .name = "item", .buffer = &target, .length = &length }};
    const result = try utils.run("patch", call);
    if (result.status == 0) {
        assert(length.? <= target.len);
        try cwd.writeFile(io, .{ .sub_path = "item", .data = target[0..length.?] });
    }
    return result;
}

// Keep the registry-only scratch and metadata off the stack of kernel jobs.
pub noinline fn run(io: std.Io, gpa: std.mem.Allocator, args: []const Bytes, input: Bytes) !u8 {
    assert(args.len > 0);
    const name = args[0];
    var out: [16384]u8 = undefined;
    var err: [1024]u8 = undefined;
    var scratch: [31712]u8 = undefined;
    var options: utils.Options = .{
        .args = args[1..],
        .stdin = input,
        .stdout = &out,
        .stderr = &err,
        .scratch = &scratch,
    };
    var entropy: [4096]u8 = undefined;
    if (eq(name, "uuidgen") or eq(name, "shuf")) {
        const bytes = if (eq(name, "uuidgen")) entropy[0..16] else &entropy;
        try io.randomSecure(bytes);
        options.entropy = bytes;
    }
    var fact: [1]utils.Entry = undefined;
    if (eq(name, "hostname") or eq(name, "id") or eq(name, "nproc") or
        eq(name, "uname") or eq(name, "whoami"))
    {
        if (args.len != 2) return error.MissingFact;
        options.args = &.{};
        fact[0] = .{ .name = name, .value = args[1] };
        options.facts = &fact;
    }
    if (eq(name, "which")) options.commands = &.{ "/usr/bin/wc", "/usr/bin/cat", "/usr/bin/sort" };
    const result = if (eq(name, "tree") or eq(name, "fd"))
        try listing(io, gpa, name, options)
    else if (eq(name, "patch"))
        try patch(io, options)
    else if (eq(name, "chmod") or eq(name, "ln") or eq(name, "mkdir") or
        eq(name, "mktemp") or eq(name, "readlink") or eq(name, "rmdir"))
        try metadata(io, name, options)
    else
        try utils.run(name, options);
    assert(result.stdout.len <= out.len);
    assert(result.stderr.len <= err.len);
    try std.Io.File.stdout().writeStreamingAll(io, result.stdout);
    try std.Io.File.stderr().writeStreamingAll(io, result.stderr);
    return result.status;
}
