//! The checksum commands `md5sum`, `sha1sum`, `sha224sum`, `sha256sum`, `sha384sum`,
//! `sha512sum` and `b2sum`, as GNU coreutils 9.4 writes and checks them
//! (src/digest.c), and Perl's `shasum` 6.02, which takes its algorithm from `-a` or, when it
//! checks, from the length of each hash. Each file operand reads whole, and `-` is standard
//! input.
const std = @import("std");
const assert = std.debug.assert;
const hash = std.crypto.hash;
const interp = @import("interp.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;
const max_len = std.math.maxInt(u32);

/// The most bytes of a digest: SHA-512 and BLAKE2b-512.
const max_digest = 64;

const Algorithm = struct { command: Bytes, label: Bytes, size: u8, bits: Bytes };

const algorithms = [_]Algorithm{
    .{ .command = "md5sum", .label = "MD5", .size = 16, .bits = "" },
    .{ .command = "sha1sum", .label = "SHA1", .size = 20, .bits = "1" },
    .{ .command = "sha224sum", .label = "SHA224", .size = 28, .bits = "224" },
    .{ .command = "sha256sum", .label = "SHA256", .size = 32, .bits = "256" },
    .{ .command = "sha384sum", .label = "SHA384", .size = 48, .bits = "384" },
    .{ .command = "sha512sum", .label = "SHA512", .size = 64, .bits = "512" },
    .{ .command = "b2sum", .label = "BLAKE2b", .size = 64, .bits = "" },
    .{ .command = "sha512224", .label = "SHA512/224", .size = 28, .bits = "512224" },
    .{ .command = "sha512256", .label = "SHA512/256", .size = 32, .bits = "512256" },
};

/// Writes the digest of `data` under algorithm `k` into `out`. Returns its length.
fn digest(k: u32, data: Bytes, out: *[max_digest]u8) u8 {
    assert(k < algorithms.len);
    assert(data.len <= max_len);
    const size = algorithms[k].size;
    switch (k) {
        0 => hash.Md5.hash(data, out[0..16], .{}),
        1 => hash.Sha1.hash(data, out[0..20], .{}),
        2 => hash.sha2.Sha224.hash(data, out[0..28], .{}),
        3 => hash.sha2.Sha256.hash(data, out[0..32], .{}),
        4 => hash.sha2.Sha384.hash(data, out[0..48], .{}),
        5 => hash.sha2.Sha512.hash(data, out[0..64], .{}),
        6 => hash.blake2.Blake2b512.hash(data, out[0..64], .{}),
        7 => hash.sha2.Sha512_224.hash(data, out[0..28], .{}),
        else => hash.sha2.Sha512_256.hash(data, out[0..32], .{}),
    }
    return size;
}

const Options = struct {
    algo: u32,
    check: bool = false,
    binary: bool = false,
    tag: bool = false,
    zero: bool = false,
    quiet: bool = false,
    status: bool = false,
    strict: bool = false,
    warn: bool = false,
    ignore_missing: bool = false,
    /// Perl's shasum, whose messages and checks differ from GNU's.
    perl: bool = false,
    name: Bytes,
    files: []const Bytes = &.{},
};

/// The checksum commands.
pub fn sums(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const slash = std.mem.findScalarLast(u8, argv[0], '/');
    const name = argv[0][if (slash) |k| k + 1 else 0..];
    const perl = std.mem.eql(u8, name, "shasum");
    const algo: u32 = if (perl) 1 else for (algorithms, 0..) |al, k| {
        if (std.mem.eql(u8, al.command, name)) break @intCast(k);
    } else 0;
    var o: Options = .{ .algo = algo, .perl = perl, .name = name };
    if (try parse(sh, argv, &o)) |status| return status;
    if (o.files.len == 0) o.files = &.{"-"};
    var status: u8 = 0;
    for (o.files) |path| {
        const ok = if (o.check) try check(sh, &o, path) else try write(sh, &o, path);
        if (!ok) status = 1;
    }
    return status;
}

fn usage(sh: *Shell, o: *const Options, comptime fmt: Bytes, args: anytype) Error!u8 {
    assert(o.name.len > 0);
    assert(fmt.len > 0);
    if (o.perl) {
        try sh.print(2, "shasum: " ++ fmt ++ "\nType shasum -h for help\n", args);
        return 1;
    }
    try sh.print(2, "{s}: " ++ fmt ++ "\nTry '{s} --help' for more information.\n", .{o.name} ++
        args ++ .{o.name});
    return 1;
}

/// Parses the options. Returns a status when they end the command.
fn parse(sh: *Shell, argv: []const Bytes, o: *Options) Error!?u8 {
    assert(argv.len > 0);
    assert(o.name.len > 0);
    var files: std.ArrayList(Bytes) = .empty;
    var i: u32 = 1;
    var done = false;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (done or arg.len < 2 or arg[0] != '-') {
            try files.append(sh.alloc(), arg);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            done = true;
            continue;
        }
        if (arg[1] == '-') {
            if (try long(sh, o, arg)) |s| return s;
            continue;
        }
        var k: u32 = 1;
        while (k < arg.len) : (k += 1) switch (arg[k]) {
            'b' => o.binary = true,
            't' => o.binary = false,
            'c' => o.check = true,
            'z' => o.zero = true,
            'w' => o.warn = true,
            's' => o.status = true,
            'q' => o.quiet = true,
            'a' => {
                const value = if (k + 1 < arg.len) arg[k + 1 ..] else if (i + 1 < argv.len) v: {
                    i += 1;
                    break :v argv[i];
                } else return try usage(sh, o, "option requires an argument -- 'a'", .{});
                if (!o.perl) return try usage(sh, o, "invalid option -- 'a'", .{});
                o.algo = bits(value) orelse return try usage(sh, o, "Unrecognized algorithm", .{});
                break;
            },
            else => |c| return try usage(sh, o, "invalid option -- '{c}'", .{c}),
        };
    }
    o.files = files.items;
    return verifyOnly(sh, o);
}

fn long(sh: *Shell, o: *Options, arg: Bytes) Error!?u8 {
    assert(arg.len > 2);
    assert(o.name.len > 0);
    const flags = [_]struct { name: Bytes, field: []const u8 }{
        .{ .name = "--binary", .field = "binary" },
        .{ .name = "--check", .field = "check" },
        .{ .name = "--tag", .field = "tag" },
        .{ .name = "--zero", .field = "zero" },
        .{ .name = "--quiet", .field = "quiet" },
        .{ .name = "--status", .field = "status" },
        .{ .name = "--strict", .field = "strict" },
        .{ .name = "--warn", .field = "warn" },
        .{ .name = "--ignore-missing", .field = "ignore_missing" },
    };
    if (std.mem.eql(u8, arg, "--text")) {
        o.binary = false;
        return null;
    }
    inline for (flags) |f| if (std.mem.eql(u8, arg, f.name)) {
        @field(o, f.field) = true;
        return null;
    };
    return try usage(sh, o, "unrecognized option '{s}'", .{arg});
}

/// GNU refuses the options of checking when it writes sums, and --tag when it checks.
fn verifyOnly(sh: *Shell, o: *const Options) Error!?u8 {
    assert(o.name.len > 0);
    assert(o.algo < algorithms.len);
    if (o.check and o.tag and !o.perl) {
        return try usage(sh, o, "the --tag option is meaningless when verifying checksums", .{});
    }
    if (o.check or o.perl) return null;
    const only = [_]struct { on: bool, name: Bytes }{
        .{ .on = o.ignore_missing, .name = "--ignore-missing" },
        .{ .on = o.quiet, .name = "--quiet" },
        .{ .on = o.status, .name = "--status" },
        .{ .on = o.strict, .name = "--strict" },
        .{ .on = o.warn, .name = "--warn" },
    };
    for (only) |f| if (f.on) {
        return try usage(sh, o, "the {s} option is meaningful only when verifying checksums", .{
            f.name,
        });
    };
    return null;
}

/// The algorithm shasum's `-a` names.
fn bits(value: Bytes) ?u32 {
    assert(value.len <= max_len);
    assert(algorithms.len > 1);
    for (algorithms[1..], 1..) |al, k| {
        if (al.bits.len > 0 and std.mem.eql(u8, al.bits, value)) return @intCast(k);
    }
    return null;
}

/// The name in a message: GNU quotes one that needs quoting for the shell.
fn shown(sh: *Shell, o: *const Options, path: Bytes) Error!Bytes {
    assert(o.name.len > 0);
    const label = if (std.mem.eql(u8, path, "-")) "standard input" else path;
    if (o.perl) return label;
    const plain = for (label) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "._-/+,:@%=", c) == null)
            break false;
    } else true;
    if (plain) return label;
    const a = sh.alloc();
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '\'');
    for (label) |c| if (c == '\'') try out.appendSlice(a, "'\\''") else try out.append(a, c);
    try out.append(a, '\'');
    assert(out.items.len >= label.len + 2);
    return out.items;
}

/// Reads an operand. A failure reports it and returns null.
fn read(sh: *Shell, o: *const Options, path: Bytes) Error!?Bytes {
    assert(o.name.len > 0);
    assert(path.len <= max_len);
    if (std.mem.eql(u8, path, "-")) return sh.takeInput();
    const a = sh.alloc();
    if (sh.isDir(a, path)) {
        try sh.print(2, "{s}: {s}: Is a directory\n", .{ o.name, try shown(sh, o, path) });
        return null;
    }
    return sh.readPath(a, path) catch |e| {
        const what = if (e == error.NotFound) "No such file or directory" else "Permission denied";
        try sh.print(2, "{s}: {s}: {s}\n", .{ o.name, try shown(sh, o, path), what });
        return null;
    };
}

/// Writes a name as a sum line holds it: a backslash, a newline or a return is escaped.
fn escaped(a: Allocator, name: Bytes) Error!Bytes {
    assert(name.len <= max_len);
    var out: std.ArrayList(u8) = .empty;
    for (name) |c| switch (c) {
        '\\' => try out.appendSlice(a, "\\\\"),
        '\n' => try out.appendSlice(a, "\\n"),
        '\r' => try out.appendSlice(a, "\\r"),
        else => try out.append(a, c),
    };
    assert(out.items.len >= name.len);
    return out.items;
}

/// Writes one file's sum line.
fn write(sh: *Shell, o: *const Options, path: Bytes) Error!bool {
    assert(o.algo < algorithms.len);
    assert(path.len <= max_len);
    const data = try read(sh, o, path) orelse return false;
    var buf: [max_digest]u8 = undefined;
    const size = digest(o.algo, data, &buf);
    const a = sh.alloc();
    const escape = !o.zero and std.mem.findAny(u8, path, "\\\n\r") != null;
    const name = if (escape) try escaped(a, path) else path;
    const lead: Bytes = if (escape) "\\" else "";
    const end: Bytes = if (o.zero) "\x00" else "\n";
    if (o.tag) {
        const label = algorithms[o.algo].label;
        try sh.print(1, "{s}{s} ({s}) = {x}{s}", .{ lead, label, name, buf[0..size], end });
        return true;
    }
    const mode: Bytes = if (o.binary) " *" else "  ";
    try sh.print(1, "{s}{x}{s}{s}{s}", .{ lead, buf[0..size], mode, name, end });
    return true;
}

/// One parsed check line: the name to read and the hash it should have.
const Line = struct { name: Bytes, hex: Bytes, escaped: bool, algo: u32 };

/// The counts that the warnings after a checked file report.
const Tally = struct {
    lines: u32 = 0,
    bad: u32 = 0,
    unread: u32 = 0,
    mismatched: u32 = 0,
};

/// Checks the sums a file lists. Returns false when a check failed.
fn check(sh: *Shell, o: *const Options, path: Bytes) Error!bool {
    assert(o.algo < algorithms.len);
    assert(path.len <= max_len);
    const data = try read(sh, o, path) orelse return false;
    var t: Tally = .{};
    var number: u32 = 0;
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |raw| {
        if (it.peek() == null and raw.len == 0) break;
        number += 1;
        const text = std.mem.trimEnd(u8, raw, "\r");
        if (text.len == 0 or text[0] == '#') continue;
        const line = try parseLine(sh, o, text) orelse {
            t.bad += 1;
            const fmt = "{s}: {s}: {d}: improperly formatted {s} checksum line\n";
            if (o.warn) try sh.print(2, fmt, .{
                o.name, try shown(sh, o, path), number, kindLabel(o),
            });
            continue;
        };
        t.lines += 1;
        try verify(sh, o, line, &t);
    }
    return report(sh, o, path, t);
}

fn kindLabel(o: *const Options) Bytes {
    assert(o.algo < algorithms.len);
    assert(o.name.len > 0);
    if (o.perl) return "SHA";
    return algorithms[o.algo].label;
}

/// Parses a check line in either format: `HASH  NAME` or `ALGO (NAME) = HASH`.
fn parseLine(sh: *Shell, o: *const Options, text: Bytes) Error!?Line {
    assert(text.len > 0);
    assert(o.algo < algorithms.len);
    const esc = text[0] == '\\';
    const body = if (esc) text[1..] else text;
    var line: Line = .{ .name = "", .hex = "", .escaped = esc, .algo = o.algo };
    if (std.mem.find(u8, body, ") = ")) |close| {
        const open = std.mem.find(u8, body, " (") orelse return null;
        if (open > close) return null;
        const label = body[0..open];
        line.name = body[open + 2 .. close];
        line.hex = body[close + 4 ..];
        if (!o.perl and !std.mem.eql(u8, label, algorithms[o.algo].label)) return null;
    } else {
        const space = std.mem.findScalar(u8, body, ' ') orelse return null;
        line.hex = body[0..space];
        var rest = body[space + 1 ..];
        if (rest.len > 0 and (rest[0] == ' ' or rest[0] == '*')) rest = rest[1..];
        line.name = rest;
    }
    if (line.name.len == 0) return null;
    for (line.hex) |c| if (!std.ascii.isHex(c)) return null;
    if (o.perl) {
        line.algo = for (algorithms[1..7], 1..) |al, k| {
            if (line.hex.len == @as(u32, al.size) * 2) break @intCast(k);
        } else return null;
    } else if (line.hex.len != @as(u32, algorithms[o.algo].size) * 2) return null;
    if (esc) line.name = try unescape(sh.alloc(), line.name) orelse return null;
    return line;
}

fn unescape(a: Allocator, name: Bytes) Error!?Bytes {
    assert(name.len <= max_len);
    var out: std.ArrayList(u8) = .empty;
    var i: u32 = 0;
    while (i < name.len) : (i += 1) {
        if (name[i] != '\\') {
            try out.append(a, name[i]);
            continue;
        }
        i += 1;
        if (i >= name.len) return null;
        try out.append(a, switch (name[i]) {
            '\\' => '\\',
            'n' => '\n',
            'r' => '\r',
            else => return null,
        });
    }
    assert(out.items.len <= name.len);
    return out.items;
}

/// Reads one listed file and compares its digest.
fn verify(sh: *Shell, o: *const Options, line: Line, t: *Tally) Error!void {
    assert(line.algo < algorithms.len);
    assert(line.name.len > 0);
    const a = sh.alloc();
    const lead: Bytes = if (line.escaped) "\\" else "";
    const name = if (line.escaped) try escaped(a, line.name) else line.name;
    const exists = std.mem.eql(u8, line.name, "-") or sh.exists(a, line.name);
    if (!exists and o.ignore_missing) return;
    const data = try read(sh, o, line.name) orelse {
        t.unread += 1;
        if (!o.status) try sh.print(1, "{s}{s}: FAILED open or read\n", .{ lead, name });
        return;
    };
    var buf: [max_digest]u8 = undefined;
    const size = digest(line.algo, data, &buf);
    var want: [max_digest]u8 = undefined;
    const bytes = std.fmt.hexToBytes(&want, line.hex) catch return;
    const ok = std.mem.eql(u8, bytes, buf[0..size]);
    if (!ok) t.mismatched += 1;
    if (o.status or (ok and o.quiet)) return;
    try sh.print(1, "{s}{s}: {s}\n", .{ lead, name, if (ok) "OK" else "FAILED" });
}

/// Writes the warnings after a checked file. Returns false when the check failed.
fn report(sh: *Shell, o: *const Options, path: Bytes, t: Tally) Error!bool {
    assert(o.name.len > 0);
    assert(path.len <= max_len);
    if (t.lines == 0) {
        try sh.print(2, "{s}: {s}: no properly formatted {s}checksum lines found\n", .{
            o.name, try shown(sh, o, path), if (o.perl) "SHA " else "",
        });
        return false;
    }
    if (!o.status) {
        if (t.bad > 0) try sh.print(2, "{s}: WARNING: {d} {s} improperly formatted\n", .{
            o.name, t.bad, if (t.bad == 1) "line is" else "lines are",
        });
        if (t.unread > 0) try sh.print(2, "{s}: WARNING: {d} listed {s} could not be read\n", .{
            o.name, t.unread, if (t.unread == 1) "file" else "files",
        });
        if (t.mismatched > 0) try sh.print(2, "{s}: WARNING: {d} computed {s} did NOT match\n", .{
            o.name, t.mismatched, if (t.mismatched == 1) "checksum" else "checksums",
        });
    }
    return t.unread == 0 and t.mismatched == 0 and !(o.strict and t.bad > 0);
}

/// BSD's `md5 [-pqr] [-c HASH] [-s STRING] [FILE]...`, as macOS 15's md5 writes it: `MD5 (f) =
/// HASH` for a file, the bare hash for standard input and for `-s`, and `[ Failed ]` after a
/// file whose hash differs from `-c`'s, with status 2.
pub fn md5(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    var flags: [128]bool = @splat(false);
    var compare: ?Bytes = null;
    var strings: std.ArrayList(Bytes) = .empty;
    var i: u32 = 1;
    while (i < argv.len and argv[i].len > 1 and argv[i][0] == '-') : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--")) {
            i += 1;
            break;
        }
        var k: u32 = 1;
        while (k < arg.len) : (k += 1) {
            const c = arg[k];
            if (c != 's' and c != 'c') {
                if (c < 128) flags[c] = true;
                continue;
            }
            const text = if (k + 1 < arg.len) arg[k + 1 ..] else text: {
                i += 1;
                if (i >= argv.len) {
                    try sh.print(2, "md5: option requires an argument -- {c}\n", .{c});
                    return 1;
                }
                break :text argv[i];
            };
            if (c == 's') try strings.append(a, text) else compare = text;
            break;
        }
    }
    for (strings.items) |text| try sh.print(1, "{s}\n", .{&md5Hex(text)});
    const files = argv[i..];
    if (files.len == 0 and strings.items.len == 0) {
        const data = sh.takeInput();
        if (flags['p']) try sh.write(1, data);
        try sh.print(1, "{s}\n", .{&md5Hex(data)});
        return 0;
    }
    var status: u8 = 0;
    for (files) |path| {
        const data = sh.readPath(a, path) catch |e| {
            status = @import("builtins.zig").toolError(sh, "md5", path, e);
            continue;
        };
        const hex = md5Hex(data);
        const failed = if (compare) |want| !std.ascii.eqlIgnoreCase(want, &hex) else false;
        if (flags['q']) try sh.print(1, "{s}", .{&hex}) else if (flags['r']) {
            try sh.print(1, "{s} {s}", .{ &hex, path });
        } else try sh.print(1, "MD5 ({s}) = {s}", .{ path, &hex });
        try sh.write(1, if (failed) " [ Failed ]\n" else "\n");
        if (failed) status = 2;
    }
    return status;
}

fn md5Hex(data: Bytes) [32]u8 {
    assert(data.len <= max_len);
    var out: [16]u8 = undefined;
    hash.Md5.hash(data, &out, .{});
    const hex = std.fmt.bytesToHex(out, .lower);
    assert(hex.len == 32);
    return hex;
}
