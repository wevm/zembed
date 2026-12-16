//! `paste` as GNU coreutils 9.7 merges lines ("paste invocation"): side by side by default,
//! or each file on one line with `-s`, with a cycling `-d` delimiter list and `-z` for NUL
//! line ends. Each file operand reads whole, and every `-` takes lines from standard input
//! in turn.
const std = @import("std");
const assert = std.debug.assert;
const interp = @import("interp.zig");
const builtins = @import("builtins.zig");
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;
const max_len = std.math.maxInt(u32);
/// The most file operands one command merges.
const max_files = 1024;

const Options = struct {
    serial: bool = false,
    end: u8 = '\n',
    list: Bytes = "\t",
    files: std.ArrayList(Bytes) = .empty,
};

/// One input's bytes and the offset of its next line. Every `-` shares one.
const Input = struct {
    data: Bytes,
    pos: u32 = 0,

    fn next(in: *Input, end: u8) ?Bytes {
        assert(in.pos <= in.data.len);
        assert(in.data.len <= max_len);
        if (in.pos >= in.data.len) return null;
        const stop: u32 = @intCast(std.mem.findScalarPos(u8, in.data, in.pos, end) orelse
            in.data.len);
        const line = in.data[in.pos..stop];
        in.pos = @intCast(@min(stop + 1, in.data.len));
        return line;
    }
};

fn usage(sh: *Shell, text: Bytes) u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(text.len > 0);
    const full = sh.alloc().print("paste: {s}\nTry 'paste --help' for more information.\n", .{
        text,
    }) catch return 1;
    sh.write(2, full) catch {};
    return 1;
}

fn parse(sh: *Shell, argv: []const Bytes, o: *Options) Error!?u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    var i: u32 = 1;
    var operands = false;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (operands or arg.len < 2 or arg[0] != '-') {
            try o.files.append(a, arg);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            operands = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--serial")) o.serial = true;
        if (std.mem.eql(u8, arg, "--zero-terminated")) o.end = 0;
        if (std.mem.startsWith(u8, arg, "--delimiters=")) o.list = arg["--delimiters=".len..];
        if (std.mem.eql(u8, arg, "--delimiters")) {
            i += 1;
            if (i >= argv.len) return usage(sh, "option '--delimiters' requires an argument");
            o.list = argv[i];
        }
        if (arg[1] == '-') continue;
        var k: u32 = 1;
        while (k < arg.len) : (k += 1) switch (arg[k]) {
            's' => o.serial = true,
            'z' => o.end = 0,
            'd' => {
                if (k + 1 < arg.len) {
                    o.list = arg[k + 1 ..];
                } else {
                    i += 1;
                    if (i >= argv.len) return usage(sh, "option requires an argument -- 'd'");
                    o.list = argv[i];
                }
                break;
            },
            else => return usage(sh, try a.print("invalid option -- '{c}'", .{arg[k]})),
        };
    }
    return null;
}

/// Reads a `-d` list's escapes. Each item is one byte, and `\0` is an empty item, which
/// the list marks with a null.
fn delimiters(sh: *Shell, list: Bytes) Error!?[]const ?u8 {
    assert(list.len <= max_len);
    assert(sh.frames.items.len <= interp.max_frames);
    var out: std.ArrayList(?u8) = .empty;
    var i: u32 = 0;
    while (i < list.len) : (i += 1) {
        if (list[i] != '\\') {
            try out.append(sh.alloc(), list[i]);
            continue;
        }
        i += 1;
        if (i >= list.len) {
            const text = "delimiter list ends with an unescaped backslash: {s}\n";
            sh.write(2, try sh.alloc().print("paste: " ++ text, .{list})) catch {};
            return null;
        }
        const byte: ?u8 = switch (list[i]) {
            '0' => null,
            'n' => '\n',
            't' => '\t',
            'b' => 8,
            'f' => 12,
            'r' => '\r',
            'v' => 11,
            else => |ch| ch,
        };
        try out.append(sh.alloc(), byte);
    }
    if (out.items.len == 0) try out.append(sh.alloc(), null);
    assert(out.items.len > 0);
    return out.items;
}

/// Merges the lines of its files.
pub fn paste(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    var o: Options = .{};
    if (try parse(sh, argv, &o)) |status| return status;
    const list = (try delimiters(sh, o.list)) orelse return 1;
    const a = sh.alloc();
    if (o.files.items.len == 0) try o.files.append(a, "-");
    if (o.files.items.len > max_files) return error.Limit;
    var stdin: ?*Input = null;
    var inputs: std.ArrayList(*Input) = .empty;
    var status: u8 = 0;
    for (o.files.items) |path| {
        if (std.mem.eql(u8, path, "-")) {
            if (stdin == null) {
                stdin = try a.create(Input);
                stdin.?.* = .{ .data = sh.takeInput() };
            }
            try inputs.append(a, stdin.?);
            continue;
        }
        // GNU paste -s goes on past a file it cannot read, and without -s reads none.
        const data = sh.readPath(a, path) catch |e| {
            status = builtins.toolError(sh, "paste", path, e);
            if (o.serial) continue;
            return status;
        };
        const in = try a.create(Input);
        in.* = .{ .data = data };
        try inputs.append(a, in);
    }
    var out: std.ArrayList(u8) = .empty;
    if (o.serial) try serial(sh, &o, list, inputs.items, &out) else {
        try parallel(sh, &o, list, inputs.items, &out);
    }
    try sh.write(1, out.items);
    return status;
}

/// Writes each file's lines on one line, the delimiters cycling from the first for each.
fn serial(
    sh: *Shell,
    o: *const Options,
    list: []const ?u8,
    inputs: []const *Input,
    out: *std.ArrayList(u8),
) Error!void {
    assert(list.len > 0);
    assert(inputs.len <= max_files);
    const a = sh.alloc();
    for (inputs) |in| {
        var k: u32 = 0;
        for (0..in.data.len + 1) |_| {
            const line = in.next(o.end) orelse break;
            if (k > 0) if (list[(k - 1) % list.len]) |d| try out.append(a, d);
            try out.appendSlice(a, line);
            k += 1;
        }
        try out.append(a, o.end);
    }
}

/// Writes one line of each file side by side until every file ends. A file that ended
/// adds an empty field, and the delimiters still separate the fields.
fn parallel(
    sh: *Shell,
    o: *const Options,
    list: []const ?u8,
    inputs: []const *Input,
    out: *std.ArrayList(u8),
) Error!void {
    assert(list.len > 0);
    assert(inputs.len > 0);
    const a = sh.alloc();
    var total: u64 = 0;
    for (inputs) |in| total += in.data.len;
    var step: u64 = 0;
    while (step <= total) : (step += 1) {
        const mark = out.items.len;
        var any = false;
        for (inputs, 0..) |in, i| {
            if (in.next(o.end)) |line| {
                any = true;
                try out.appendSlice(a, line);
            }
            if (i + 1 < inputs.len) if (list[i % list.len]) |d| try out.append(a, d);
        }
        if (!any) {
            out.shrinkRetainingCapacity(mark);
            return;
        }
        try out.append(a, o.end);
    }
    return error.Limit;
}
