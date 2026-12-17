//! Stdin byte filters for SH-013. The packet lists reference versions and departures.
const std = @import("std");
const c = @import("context.zig");
const Bytes = []const u8;
const Writer = std.Io.Writer;
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const hash = std.crypto.hash;
const flate = std.compress.flate;

pub const names = [_][]const u8{
    "base32",    "base64",    "b2sum",     "cksum",  "md5sum",  "sha1sum", "sha224sum",
    "sha256sum", "sha384sum", "sha512sum", "shasum", "strings", "xxd",     "od",
    "hexdump",   "dd",        "gzip",      "gunzip", "zcat",
};

pub fn accepts(name: Bytes, args: c.Args) bool {
    assert(args.len <= max_len);
    assert(name.len <= max_len);
    _ = dispatch(name, args, null) catch return false;
    return true;
}

pub fn acceptsFile(name: Bytes, args: c.Args) bool {
    assert(args.len <= max_len);
    assert(name.len <= max_len);
    // These file modes need a different output format or can modify another file.
    for ([_]Bytes{ "dd", "gzip", "gunzip", "xxd" }) |key| if (eq(name, key)) return false;
    if (args.len > 0 and eq(args[args.len - 1], "-")) return false;
    return accepts(name, args);
}

pub fn run(name: Bytes, ctx: c.Context) c.Error!u8 {
    assert(ctx.args.len <= max_len);
    assert(name.len <= max_len);
    if (ctx.stdin.len > std.math.maxInt(u32)) return error.Limit;
    return dispatch(name, ctx.args, ctx);
}

fn eq(a: Bytes, b: Bytes) bool {
    assert(a.len <= max_len);
    assert(b.len <= max_len);
    return std.mem.eql(u8, a, b);
}

fn dispatch(name: Bytes, argv: c.Args, ctx: ?c.Context) c.Error!u8 {
    assert(argv.len <= max_len);
    assert(name.len <= max_len);
    var args = Flags{ .args = argv };
    if (eq(name, "dd")) return copy(argv, ctx);
    if (argv.len != 0 and eq(argv[argv.len - 1], "-")) {
        args.args = argv[0 .. argv.len - 1];
        args.dash = true;
    }
    if (eq(name, "base32") or eq(name, "base64")) return base(name, &args, ctx);
    if (eq(name, "strings")) return strings(&args, ctx);
    if (eq(name, "xxd")) return xxd(&args, ctx);
    if (eq(name, "od") or eq(name, "hexdump")) return dump(eq(name, "od"), &args, ctx);
    if (eq(name, "gzip") or eq(name, "gunzip") or eq(name, "zcat")) {
        return gzip(name, &args, ctx);
    }
    return checksum(name, &args, ctx);
}

// Consume option values only on request. Never treat an unknown operand as stdin.
const Flags = struct {
    args: c.Args,
    rest: Bytes = "",
    dash: bool = false,

    fn next(self: *Flags, comptime aliases: anytype) c.Error!?u8 {
        assert(self.args.len <= max_len);
        assert(self.rest.len <= max_len);
        if (self.rest.len == 0) {
            if (self.args.len == 0) return null;
            assert(self.args.len != 0);
            const arg = try self.value();
            if (arg.len < 2 or arg[0] != '-') return error.Unsupported;
            if (eq(arg, "--") and self.args.len == 0) return null;
            if (arg[1] == '-') {
                inline for (aliases) |alias| {
                    if (eq(arg[2..], alias[1])) return alias[0];
                    if (alias.len == 3 and std.mem.startsWith(u8, arg[2..], alias[1] ++ "=")) {
                        self.rest = arg[3 + alias[1].len ..];
                        if (self.rest.len == 0) return error.Unsupported;
                        return alias[0];
                    }
                }
                return error.Unsupported;
            }
            self.rest = arg[1..];
        }
        const flag = self.rest[0];
        self.rest = self.rest[1..];
        return flag;
    }

    fn value(self: *Flags) c.Error!Bytes {
        assert(self.args.len <= max_len);
        assert(self.rest.len <= max_len);
        if (self.rest.len > 0) {
            defer self.rest = "";
            return self.rest;
        }
        if (self.args.len == 0) return error.Unsupported;
        defer self.args = self.args[1..];
        return self.args[0];
    }
};

/// The second file operand of base32 or base64, or null when there is none.
fn extraOperand(args: *const Flags) ?Bytes {
    assert(args.args.len <= max_len);
    assert(args.rest.len == 0);
    var seen = false;
    var i: u32 = 0;
    var operands = false;
    while (i < args.args.len) : (i += 1) {
        const arg = args.args[i];
        if (!operands and eq(arg, "--")) {
            operands = true;
            continue;
        }
        if (!operands and arg.len > 1 and arg[0] == '-') {
            if (eq(arg, "-w") or eq(arg, "-b")) i += 1;
            continue;
        }
        if (seen) return arg;
        seen = true;
    }
    return if (seen and args.dash) "-" else null;
}

fn number(s: Bytes) c.Error!u32 {
    assert(s.len <= max_len);
    if (s.len == 0) return error.Unsupported;
    assert(s.len != 0);
    for (s) |ch| if (!std.ascii.isDigit(ch)) return error.Unsupported;
    return std.fmt.parseInt(u32, s, 10) catch error.Unsupported;
}

const pad_digit = 0xfe;
const invalid_digit = 0xff;

fn base(name: Bytes, args: *Flags, context: ?c.Context) c.Error!u8 {
    assert(args.args.len <= max_len);
    assert(name.len <= max_len);
    // GNU base64 reads one file: a second operand is an error, as base64.c reports it.
    if (extraOperand(args)) |extra| {
        const ctx = context orelse return 0;
        try ctx.err.print("{s}: extra operand \u{2018}{s}\u{2019}\n", .{ name, extra });
        try ctx.err.print("Try '{s} --help' for more information.\n", .{name});
        return 1;
    }
    var decode = false;
    var ignore = false;
    var wrap: u32 = 76;
    while (try args.next(.{
        .{ 'd', "decode" }, .{ 'i', "ignore-garbage" }, .{ 'w', "wrap", true },
    })) |flag| switch (flag) {
        'd' => decode = true,
        'D' => if (eq(name, "base64")) {
            decode = true;
        } else return error.Unsupported,
        'i' => ignore = true,
        'w' => wrap = try number(try args.value()),
        'b' => if (eq(name, "base64")) {
            wrap = try number(try args.value());
        } else return error.Unsupported,
        else => return error.Unsupported,
    };
    const ctx = context orelse return 0;
    const alphabet32 = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";
    const alphabet64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    const alphabet: Bytes = if (eq(name, "base32")) alphabet32 else alphabet64;
    const width: u4 = if (alphabet.len == 32) 5 else 6;
    const group: u8 = if (width == 5) 8 else 4;
    if (!decode) return encode(ctx, alphabet, width, group, wrap);

    var block: [8]u8 = undefined;
    var count: u8 = 0;
    for (ctx.stdin) |ch| {
        if (ch == '\n') continue;
        if (ch == '=') {
            block[count] = pad_digit;
        } else if (std.mem.findScalar(u8, alphabet, ch)) |i| {
            block[count] = @intCast(i);
        } else if (ignore) continue else block[count] = invalid_digit;
        count += 1;
        if (count == group) {
            if (!try decodeBlock(ctx.out, block[0..count], width)) break;
            count = 0;
        }
    } else {
        if (count == 0) return 0;
        assert(count != 0);
        // GNU base32 leaves a short block unread if the last input byte is padding.
        // Without -i a final newline counts as that byte, but not as a symbol.
        const padded = block[count - 1] == pad_digit;
        const newline = !ignore and ctx.stdin[ctx.stdin.len - 1] == '\n';
        if (width == 6 or !padded or newline) {
            if (try decodeBlock(ctx.out, block[0..count], width)) {
                if (width == 5 or !padded) return 0;
            }
        }
    }
    try ctx.err.print("{s}: invalid input\n", .{name});
    return 1;
}

fn decodeBlock(out: *Writer, block: Bytes, width: u4) c.Error!bool {
    assert(block.len != 0);
    assert(block.len <= 8);
    var bits: u16 = 0;
    var left: u4 = 0;
    var padding = false;
    for (block) |digit| {
        if (digit == pad_digit) {
            if (left == 0) return false;
            assert(left != 0);
            padding = true;
            continue;
        }
        if (padding or digit == invalid_digit) return false;
        bits = (bits << width) | digit;
        left += width;
        if (left >= 8) {
            left -= 8;
            try out.writeByte(@truncate(bits >> left));
        }
    }
    return left < width and bits & ((@as(u16, 1) << left) - 1) == 0;
}

fn encode(ctx: c.Context, alphabet: Bytes, width: u4, group: u8, wrap: u32) c.Error!u8 {
    assert(alphabet.len == @as(u32, 1) << width);
    assert(std.math.isPowerOfTwo(group));
    var bits: u16 = 0;
    var left: u4 = 0;
    var col: u32 = 0;
    const count = (@as(u64, @intCast(ctx.stdin.len)) * 8 + width - 1) / width;
    const padded = std.mem.alignForward(u64, count, group);
    var input = ctx.stdin;
    for (0..@as(u32, std.math.cast(u32, padded) orelse return error.Limit)) |i| {
        var ch: u8 = '=';
        if (i < count) {
            if (left < width) {
                bits = (bits << 8) | (if (input.len != 0) input[0] else @as(u8, 0));
                if (input.len != 0) input = input[1..];
                left += 8;
            }
            left -= width;
            ch = alphabet[(bits >> left) & (alphabet.len - 1)];
        }
        try ctx.out.writeByte(ch);
        col += 1;
        if (col == wrap) {
            try ctx.out.writeByte('\n');
            col = 0;
        }
    }
    if (wrap != 0 and col != 0) try ctx.out.writeByte('\n');
    return 0;
}

const algorithms = .{
    .{ "md5sum", "MD5", hash.Md5, "md5" },
    .{ "sha1sum", "SHA1", hash.Sha1, "sha1" },
    .{ "sha224sum", "SHA224", hash.sha2.Sha224, "sha224" },
    .{ "sha256sum", "SHA256", hash.sha2.Sha256, "sha256" },
    .{ "sha384sum", "SHA384", hash.sha2.Sha384, "sha384" },
    .{ "sha512sum", "SHA512", hash.sha2.Sha512, "sha512" },
    .{ "b2sum", "BLAKE2b", hash.blake2.Blake2b512, "blake2b" },
};

fn algorithm(name: Bytes, value: Bytes) c.Error!Bytes {
    assert(name.len <= max_len);
    assert(value.len <= max_len);
    if (eq(name, "shasum")) {
        if (eq(value, "512224")) return "sha512224sum";
        if (eq(value, "512256")) return "sha512256sum";
        inline for (algorithms) |a| {
            if (comptime std.mem.startsWith(u8, a[3], "sha")) {
                if (eq(value, a[3][3..])) return a[0];
            }
        }
    } else if (eq(name, "cksum")) {
        if (eq(value, "crc")) return "cksum";
        inline for (algorithms) |a| if (eq(value, a[3])) return a[0];
    }
    return error.Unsupported;
}

fn checksum(name: Bytes, args: *Flags, context: ?c.Context) c.Error!u8 {
    assert(args.args.len <= max_len);
    assert(name.len <= max_len);
    const crc = eq(name, "cksum");
    const sha = eq(name, "shasum");
    var algo: Bytes = if (sha) "sha1sum" else name;
    var binary = false;
    var zero = false;
    var tag = crc;
    while (args.args.len != 0 or args.rest.len != 0) {
        if (args.rest.len == 0 and eq(args.args[0], "--tag")) {
            tag = true;
            _ = try args.value();
            continue;
        }
        if (crc and args.rest.len == 0 and eq(args.args[0], "--untagged")) {
            tag = false;
            _ = try args.value();
            continue;
        }
        switch (try args.next(.{
            .{ 'a', "algorithm", true }, .{ 'b', "binary" }, .{ 't', "text" }, .{ 'z', "zero" },
        }) orelse break) {
            'a' => algo = try algorithm(name, try args.value()),
            'b', 't' => |f| if (!crc) {
                binary = f == 'b';
            } else return error.Unsupported,
            'z' => if (!sha) {
                zero = true;
            } else return error.Unsupported,
            else => return error.Unsupported,
        }
    }
    const end: u8 = if (zero) 0 else '\n';
    if (crc and eq(algo, "cksum")) {
        const ctx = context orelse return 0;
        var digest = std.hash.crc.@"CRC-32/CKSUM".init();
        digest.update(ctx.stdin);
        var n = ctx.stdin.len;
        while (n != 0) : (n >>= 8) digest.update(&.{@truncate(n)});
        try ctx.out.print("{d} {d}", .{ digest.final(), ctx.stdin.len });
        if (args.dash or ctx.input_name != null)
            try ctx.out.print(" {s}", .{ctx.input_name orelse "-"});
        try ctx.out.writeByte(end);
        return 0;
    }
    const ctx = context orelse return 0;
    return printDigest(ctx, algo, tag, binary, end);
}

fn printDigest(
    ctx: c.Context,
    algo: Bytes,
    tag: bool,
    binary: bool,
    end: u8,
) c.Error!u8 {
    assert(ctx.args.len <= max_len);
    assert(algo.len <= max_len);
    var digest: [64]u8 = undefined;
    var label: Bytes = undefined;
    var size: u32 = undefined;
    inline for (algorithms ++ .{
        .{ "sha512224sum", "SHA512/224", hash.sha2.Sha512_224 },
        .{ "sha512256sum", "SHA512/256", hash.sha2.Sha512_256 },
    }) |a| {
        if (eq(algo, a[0])) {
            a[2].hash(ctx.stdin, digest[0..a[2].digest_length], .{});
            label = a[1];
            size = a[2].digest_length;
            break;
        }
    } else return error.Unsupported;
    const path = ctx.input_name orelse "-";
    const escape = end != 0 and std.mem.findAny(u8, path, "\\\r\n") != null;
    if (escape) try ctx.out.writeByte('\\');
    if (!tag) try ctx.out.print("{x}", .{digest[0..size]});
    if (tag) try ctx.out.print("{s} (", .{label});
    if (!tag) try ctx.out.writeAll(if (binary) " *" else "  ");
    if (!escape) try ctx.out.writeAll(path) else for (path) |ch| switch (ch) {
        '\\' => try ctx.out.writeAll("\\\\"),
        '\n' => try ctx.out.writeAll("\\n"),
        '\r' => try ctx.out.writeAll("\\r"),
        else => try ctx.out.writeByte(ch),
    };
    if (tag) try ctx.out.print(") = {x}", .{digest[0..size]});
    try ctx.out.writeByte(end);
    return 0;
}

fn strings(args: *Flags, context: ?c.Context) c.Error!u8 {
    assert(args.args.len <= max_len);
    assert(args.rest.len <= max_len);
    var min: u32 = 4;
    var radix: u8 = 0;
    var spaces = false;
    while (try args.next(.{
        .{ 'a', "all" },                    .{ 'n', "bytes", true }, .{ 't', "radix", true },
        .{ 'w', "include-all-whitespace" },
    })) |flag| switch (flag) {
        'a' => {},
        'w' => spaces = true,
        'o' => radix = 'o',
        't' => {
            const value = try args.value();
            if (value.len != 1) return error.Unsupported;
            assert(value.len == 1);
            if (std.mem.findScalar(u8, "dox", value[0]) == null) return error.Unsupported;
            radix = value[0];
        },
        'n' => min = try number(try args.value()),
        '0'...'9' => {
            min = flag - '0';
            for (args.rest) |ch| {
                if (!std.ascii.isDigit(ch) or min > 214748363) return error.Unsupported;
                min = min * 10 + (ch - '0');
            }
            args.rest = "";
        },
        else => return error.Unsupported,
    };
    if (min == 0) return error.Unsupported;
    const ctx = context orelse return 0;
    var start: u32 = 0;
    while (start < ctx.stdin.len) {
        var end = start;
        for (ctx.stdin[start..]) |ch| {
            if (spaces and std.ascii.isWhitespace(ch)) {
                end += 1;
                continue;
            }
            if (!std.ascii.isPrint(ch) and ch != '\t') break;
            end += 1;
        }
        if (end - start >= min) {
            switch (radix) {
                'x' => try ctx.out.print("{x: >7} ", .{start}),
                'o' => try ctx.out.print("{o: >7} ", .{start}),
                'd' => try ctx.out.print("{d: >7} ", .{start}),
                else => {},
            }
            try ctx.out.writeAll(ctx.stdin[start..end]);
            try ctx.out.writeByte('\n');
        }
        start = end +| 1;
    }
    return 0;
}

fn ascii(out: *Writer, line: Bytes) c.Error!void {
    assert(line.len <= max_len);
    for (line) |ch| try out.writeByte(if (std.ascii.isPrint(ch)) ch else '.');
}

fn unhex(ctx: c.Context) c.Error!u8 {
    assert(ctx.args.len <= max_len);
    assert(ctx.stdin.len <= max_len);
    var high: ?u8 = null;
    for (ctx.stdin) |ch| {
        if (std.ascii.isWhitespace(ch)) continue;
        const digit = std.fmt.charToDigit(ch, 16) catch return 1;
        if (high) |h| {
            try ctx.out.writeByte(h << 4 | digit);
            high = null;
        } else high = digit;
    }
    return 0;
}

fn xxd(args: *Flags, context: ?c.Context) c.Error!u8 {
    assert(args.args.len <= max_len);
    assert(args.rest.len <= max_len);
    var mode: u8 = 0;
    var reverse = false;
    var upper = false;
    var columns: ?u32 = null;
    var group: ?u32 = null;
    var skip: u32 = 0;
    var length: u32 = std.math.maxInt(u32);
    while (try args.next(.{})) |flag| switch (flag) {
        'p', 'b', 'i' => mode = flag,
        'u' => upper = true,
        'r' => reverse = true,
        'c' => columns = try number(try args.value()),
        'g' => group = try number(try args.value()),
        's' => skip = try number(try args.value()),
        'l' => length = try number(try args.value()),
        else => return error.Unsupported,
    };
    const width = columns orelse switch (mode) {
        'p' => @as(u32, 30),
        'b' => 6,
        'i' => 12,
        else => 16,
    };
    if (width > 256 or (width == 0 and mode != 'p')) return error.Unsupported;
    if (reverse and (mode != 'p' or skip != 0 or length != std.math.maxInt(u32))) {
        return error.Unsupported;
    }
    const ctx = context orelse return 0;
    if (reverse) return unhex(ctx);
    if (skip > ctx.stdin.len) {
        try ctx.err.writeAll("xxd: Sorry, cannot seek.\n");
        return 4;
    }
    const cols = if (width == 0) std.math.maxInt(u32) else width;
    const size = group orelse if (mode == 'b') @as(u32, 1) else 2;
    const stride = if (size == 0) cols else size;
    const out = ctx.out;
    var pos = skip;
    const stop: u32 = @intCast(@min(skip +| length, ctx.stdin.len));
    while (pos < stop) {
        const row = ctx.stdin[pos..@min(stop, pos +| cols)];
        assert(row.len <= ctx.stdin.len);
        const address = mode != 'p' and mode != 'i';
        if (address) try out.print("{x:0>8}: ", .{pos});
        if (mode == 'i') try out.writeAll("  ");
        for (row, 0..) |ch, i| {
            if (i != 0 and address and i % stride == 0) try out.writeByte(' ');
            if (mode == 'i') try out.writeAll(if (upper) "0X" else "0x");
            if (mode == 'b') try out.print("{b:0>8}", .{ch}) else if (upper)
                try out.print("{X:0>2}", .{ch})
            else
                try out.print("{x:0>2}", .{ch});
            if (mode == 'i' and pos + i + 1 < stop) {
                try out.writeAll(if (i + 1 == cols) "," else ", ");
            }
        }
        if (address) {
            const digits: u32 = if (mode == 'b') 8 else 2;
            const blanks = (cols - row.len) * digits + (cols - 1) / stride - (row.len - 1) / stride;
            try out.splatByteAll(' ', blanks + 2);
            try ascii(out, row);
        }
        try out.writeByte('\n');
        pos += @intCast(row.len);
    }
    return 0;
}

fn addressOf(out: *Writer, radix: u8, pos: u32) c.Error!void {
    switch (radix) {
        'o' => try out.print("{o:0>7}", .{pos}),
        'd' => try out.print("{d:0>7}", .{pos}),
        'x' => try out.print("{x:0>6}", .{pos}),
        'h' => try out.print("{x:0>7}", .{pos}),
        'C' => try out.print("{x:0>8}", .{pos}),
        'n' => {},
        else => unreachable,
    }
}

fn character(out: *Writer, ch: u8) c.Error!void {
    if (std.ascii.isPrint(ch)) return out.print("   {c}", .{ch});
    if (std.mem.findScalar(u8, "\x00\x07\x08\t\n\x0b\x0c\r", ch)) |i| {
        return out.print("  \\{c}", .{"0abtnvfr"[i]});
    }
    try out.print(" {o:0>3}", .{ch});
}

fn words(out: *Writer, row: Bytes, kind: Bytes, od: bool) c.Error!void {
    const size: u32 = if (kind.len == 1) 1 else kind[1] - '0';
    assert(size > 0);
    assert(size <= 4);
    var i: u32 = 0;
    while (i < row.len) : (i += size) {
        var buf: [4]u8 = @splat(0);
        const part = row[i..@min(i + size, row.len)];
        assert(part.len <= row.len);
        @memcpy(buf[0..part.len], part);
        const n = std.mem.readInt(u32, &buf, .little);
        if (!od and size == 2 and kind.len == 3) try out.writeAll("   ");
        switch (kind[0]) {
            'c' => try character(out, buf[0]),
            'x' => try out.print(" {x:0>[1]}", .{ n, size * 2 }),
            'o' => try out.print(" {o:0>[1]}", .{ n, (size * 8 + 2) / 3 }),
            'u' => try out.print(" {d: >[1]}", .{ n, @max(3, size * 5 / 2) }),
            'd' => {
                // The field's top bit is its sign, as GNU od reads a signed type.
                const shift: u5 = @intCast(32 - size * 8);
                const v: i32 = @as(i32, @bitCast(n << shift)) >> shift;
                var text: [12]u8 = undefined;
                const digits = std.fmt.bufPrint(&text, "{d}", .{v}) catch unreachable;
                try out.print(" {s: >[1]}", .{ digits, if (size == 1) 4 else size * 5 / 2 + 1 });
            },
            else => unreachable,
        }
    }
    const cols: u32 = if (kind.len == 3) 8 else if (size == 2) 5 else 4;
    // Match util-linux hexdump even on a short row. The psh builtin omits this padding.
    if (!od) try out.splatByteAll(' ', (16 - i) / size * cols);
}

fn canonical(out: *Writer, row: Bytes) c.Error!void {
    assert(row.len <= max_len);
    try out.writeByte(' ');
    for (0..16) |i| {
        if (i == 8) try out.writeByte(' ');
        if (i < row.len) try out.print(" {x:0>2}", .{row[i]}) else try out.writeAll("   ");
    }
    try out.writeAll("  |");
    try ascii(out, row);
    try out.writeByte('|');
}

/// The most -t formats one od command takes.
const max_kinds = 8;

/// The bytes and the printed width of one od field of a format.
fn fieldOf(kind: Bytes) struct { size: u32, width: u32 } {
    assert(kind.len > 0);
    assert(kind.len <= 2);
    if (kind[0] == 'c') return .{ .size = 1, .width = 3 };
    const size: u32 = kind[1] - '0';
    const width: u32 = switch (kind[0]) {
        'x' => size * 2,
        'o' => (size * 8 + 2) / 3,
        'd' => if (size == 1) 4 else size * 5 / 2 + 1,
        else => @max(3, size * 5 / 2),
    };
    return .{ .size = size, .width = width };
}

/// Writes one 16-byte block of od output in several formats, one line each, padding each
/// format's fields to the widest format's block as GNU od's `pad_width` does.
fn odRows(out: *Writer, row: Bytes, kinds: []const Bytes, radix: u8, pos: u32) c.Error!void {
    assert(kinds.len > 1);
    assert(row.len <= 16);
    var block: u32 = 0;
    for (kinds) |k| {
        const f = fieldOf(k);
        block = @max(block, (f.width + 1) * (16 / f.size));
    }
    for (kinds, 0..) |k, line| {
        if (line == 0) try addressOf(out, radix, pos) else if (radix != 'n') {
            try out.splatByteAll(' ', if (radix == 'x') 6 else 7);
        }
        const f = fieldOf(k);
        const fields: u32 = 16 / f.size;
        const pad = block - (f.width + 1) * fields;
        const filled: u32 = @intCast((row.len + f.size - 1) / f.size);
        var remaining = pad;
        var i = fields;
        while (i > fields - filled) : (i -= 1) {
            const next = pad * (i - 1) / fields;
            const index = (fields - i) * f.size;
            var text: [16]u8 = undefined;
            var w: Writer = .fixed(&text);
            try words(&w, row[index..@min(index + f.size, row.len)], k, true);
            const field = std.mem.trimStart(u8, w.buffered(), " ");
            try out.writeByte(' ');
            try out.splatByteAll(' ', remaining - next + f.width -| @as(u32, @intCast(field.len)));
            try out.writeAll(field);
            remaining = next;
        }
        try out.writeByte('\n');
    }
}

fn kindOf(od: bool, flag: u8, args: *Flags) c.Error!Bytes {
    assert(args.args.len <= max_len);
    assert(flag != 0);
    const k: Bytes = switch (flag) {
        'b' => "o1",
        'c' => "c",
        'x' => if (od) "x2" else "x2h",
        'C' => if (!od) "C" else return error.Unsupported,
        'o' => if (od) "o2" else return error.Unsupported,
        'd' => if (od) "u2" else return error.Unsupported,
        't' => if (od) try args.value() else return error.Unsupported,
        else => return error.Unsupported,
    };
    if (!od or eq(k, "c")) return k;
    if (k.len != 2) return error.Unsupported;
    if (std.mem.findScalar(u8, "xoud", k[0]) == null) return error.Unsupported;
    if (std.mem.findScalar(u8, "124", k[1]) == null) return error.Unsupported;
    return k;
}

/// The bytes of one od line that -w names. Several formats keep GNU od's 16-byte block.
fn lineWidth(args: *Flags) c.Error!u32 {
    assert(args.args.len <= max_len);
    const width = try number(try args.value());
    if (width == 0 or width > 256) return error.Unsupported;
    assert(width <= 256);
    return width;
}

fn dump(od: bool, args: *Flags, context: ?c.Context) c.Error!u8 {
    assert(args.args.len <= max_len);
    assert(args.rest.len <= max_len);
    var radix: u8 = if (od) 'o' else 'h';
    var kind: ?Bytes = null;
    // od prints each of several -t formats on its own line, as GNU od does.
    var kinds: [max_kinds]Bytes = undefined;
    var count: u32 = 0;
    var verbose = false;
    var skip: u32 = 0;
    var length: u32 = std.math.maxInt(u32);
    var width: u32 = 16;
    while (try args.next(.{})) |flag| {
        if (flag == 'v') {
            verbose = true;
        } else if (od and flag == 'w') {
            width = try lineWidth(args);
        } else if (flag == (if (od) @as(u8, 'j') else 's')) {
            skip = try number(try args.value());
        } else if (flag == (if (od) @as(u8, 'N') else 'n')) {
            length = try number(try args.value());
        } else if (od and flag == 'A') {
            const v = try args.value();
            if (v.len != 1) return error.Unsupported;
            assert(v.len == 1);
            if (std.mem.findScalar(u8, "doxn", v[0]) == null) return error.Unsupported;
            radix = v[0];
        } else {
            if (kind != null and !od) return error.Unsupported;
            if (count == max_kinds) return error.Unsupported;
            const k = try kindOf(od, flag, args);
            kind = k;
            if (!od and eq(k, "C")) radix = 'C';
            kinds[count] = k;
            count += 1;
        }
    }
    if (width != 16 and count > 1) return error.Unsupported;
    const ctx = context orelse return 0;
    if (!od and length == 0) return 0;
    if (skip > ctx.stdin.len and od) {
        try ctx.err.writeAll("od: cannot skip past end of combined input\n");
        return 1;
    }
    const end: u32 = @intCast(@min(ctx.stdin.len, skip +| length));
    var pos = skip;
    var repeat = false;
    while (pos < end) : (pos +|= width) {
        const row = ctx.stdin[pos..@min(pos +| width, end)];
        if (!verbose and pos != skip and eq(row, ctx.stdin[pos - width .. pos])) {
            if (!repeat) try ctx.out.writeAll("*\n");
            repeat = true;
            continue;
        }
        repeat = false;
        if (od and count > 1) {
            try odRows(ctx.out, row, kinds[0..count], radix, pos);
            continue;
        }
        try addressOf(ctx.out, radix, pos);
        const format = kind orelse if (od) "o2" else "x2";
        if (radix == 'C') try canonical(ctx.out, row) else try words(ctx.out, row, format, od);
        try ctx.out.writeByte('\n');
    }
    if (radix != 'n' and (od or end > 0)) {
        try addressOf(ctx.out, radix, end);
        try ctx.out.writeByte('\n');
    }
    return 0;
}

fn scale(s: Bytes) c.Error!u32 {
    assert(s.len <= max_len);
    if (s.len < 2) return number(s);
    assert(s.len >= 2);
    const factor: u32 = switch (s[s.len - 1]) {
        'b' => 512,
        'K', 'k' => 1024,
        'M' => 1024 * 1024,
        'G' => 1024 * 1024 * 1024,
        else => return number(s),
    };
    return std.math.mul(u32, try number(s[0 .. s.len - 1]), factor) catch error.Unsupported;
}

fn copy(args: c.Args, context: ?c.Context) c.Error!u8 {
    var bs: ?u32 = null;
    var ibs: u32 = 512;
    var obs: u32 = 512;
    var skip: u32 = 0;
    var count: u32 = std.math.maxInt(u32);
    var quiet = false;
    for (args) |arg| {
        if (eq(arg, "status=none") or eq(arg, "status=noxfer")) {
            quiet = eq(arg, "status=none");
            continue;
        }
        const i = std.mem.findScalar(u8, arg, '=') orelse return error.Unsupported;
        const key = arg[0..i];
        assert(key.len <= arg.len);
        const n = try scale(arg[i + 1 ..]);
        if (eq(key, "skip")) {
            skip = n;
        } else if (eq(key, "count")) {
            count = n;
        } else if (n == 0) {
            return error.Unsupported;
        } else if (eq(key, "bs")) {
            bs = n;
        } else if (eq(key, "ibs")) {
            ibs = n;
        } else if (eq(key, "obs")) {
            obs = n;
        } else return error.Unsupported;
    }
    const ctx = context orelse return 0;
    ibs = bs orelse ibs;
    obs = bs orelse obs;
    assert(ibs > 0);
    assert(obs > 0);
    const start = @min(skip *| ibs, ctx.stdin.len);
    const n = @min(count *| ibs, ctx.stdin.len - start);
    try ctx.out.writeAll(ctx.stdin[start..][0..n]);
    // No clock or throughput estimate. Default to the records of status=noxfer.
    if (!quiet) {
        if (@as(u64, skip) * ibs > ctx.stdin.len) {
            try ctx.err.writeAll("dd: 'standard input': cannot skip to specified offset\n");
        }
        try ctx.err.print("{d}+{d} records in\n{d}+{d} records out\n", .{
            n / ibs, @intFromBool(n % ibs != 0), n / obs, @intFromBool(n % obs != 0),
        });
    }
    return 0;
}

fn gzip(name: Bytes, args: *Flags, context: ?c.Context) c.Error!u8 {
    assert(args.args.len <= max_len);
    assert(name.len <= max_len);
    var decode = !eq(name, "gzip");
    var check = false;
    while (try args.next(.{
        .{ 'd', "decompress" }, .{ 'd', "uncompress" }, .{ 't', "test" },
        .{ 'c', "stdout" },     .{ 'c', "to-stdout" },  .{ 'n', "no-name" },
    })) |flag| switch (flag) {
        'c', 'n' => {},
        'd' => decode = true,
        't' => check = true,
        else => return error.Unsupported,
    };
    const ctx = context orelse return 0;
    if (!decode and !check) {
        // Stored DEFLATE blocks avoid the compressor's large match tables.
        var stream = try flate.Compress.Raw.init(ctx.out, &.{}, .gzip);
        try stream.writer.writeAll(ctx.stdin);
        try stream.finish();
        return 0;
    }
    const window = try ctx.allocator.alloc(u8, flate.max_window_len);
    assert(window.len == flate.max_window_len);
    defer ctx.allocator.free(window);
    var source = std.Io.Reader.fixed(ctx.stdin);
    var budget: u32 = 64 << 20;
    while (true) {
        const start = source.seek;
        var stream = flate.Decompress.init(&source, .gzip, window);
        var crc = std.hash.Crc32.init();
        var total: u32 = 0;
        while (true) {
            stream.reader.fillMore() catch |failure| switch (failure) {
                error.EndOfStream => break,
                error.ReadFailed => {
                    const data = ctx.stdin[start..];
                    const wrong = data.len >= 2 and !std.mem.startsWith(u8, data, "\x1f\x8b");
                    const eof = "unexpected end of file";
                    const message: Bytes = if (wrong) "not in gzip format" else eof;
                    try ctx.err.print("\ngzip: stdin: {s}\n", .{message});
                    return 1;
                },
            };
            const chunk = stream.reader.buffered();
            if (chunk.len > budget) return error.Limit;
            budget -= @intCast(chunk.len);
            total += @intCast(chunk.len);
            crc.update(chunk);
            if (!check) try ctx.out.writeAll(chunk);
            stream.reader.toss(chunk.len);
        }
        const footer = stream.container_metadata.gzip;
        if (source.seek <= start) return error.Limit;
        if (footer.crc != crc.final()) {
            try ctx.err.writeAll("\ngzip: stdin: invalid compressed data--crc error\n");
            return 1;
        }
        if (footer.count != total) {
            try ctx.err.writeAll("\ngzip: stdin: invalid compressed data--length error\n");
            return 1;
        }
        if (source.bufferedLen() == 0) return 0;
    }
}
