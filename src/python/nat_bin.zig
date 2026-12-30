//! The byte work behind `lib/binascii.py`: hex, base64, uuencode and quoted-printable
//! conversions and the CRC-32 and CRC-CCITT checksums, as CPython 3.15's `binascii` computes
//! them. The Python module checks and converts arguments, and each native here takes bytes,
//! returns bytes or an int, and raises the module's `Error` class, which it receives as its
//! first argument, with CPython's messages.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const natives = @import("natives.zig");
const text = @import("text.zig");
const seq = @import("seq.zig");
const object = @import("object.zig");
const num = @import("num.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;
const Args = natives.Args;
const Entry = natives.Entry;
const Buf = text.Buf;

fn native(comptime name: []const u8, comptime f: natives.Fn) Entry {
    comptime assert(name.len > 0);
    comptime assert(std.mem.startsWith(u8, name, "bin_"));
    return .{ .owner = .native, .name = name, .func = f, .kind = .function };
}

pub const entries = [_]Entry{
    native("bin_a2b_uu", a2bUu),
    native("bin_b2a_uu", b2aUu),
    native("bin_a2b_base64", a2bBase64),
    native("bin_b2a_base64", b2aBase64),
    native("bin_a2b_hex", a2bHex),
    native("bin_crc32", crc32),
    native("bin_crc_hqx", crcHqx),
    native("bin_a2b_qp", a2bQp),
    native("bin_b2a_qp", b2aQp),
};

const base64_pad = '=';
const std_alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

/// The bytes of a bytes or bytearray argument. The slice stays valid until the next
/// collection, which no allocation in a native triggers.
pub fn bytesArg(vm: *Vm, v: Value) Err![]const u8 {
    if (!seq.isBytes(vm, v)) {
        const name = object.typeName(vm, v);
        return vm.typeError("a bytes-like object is required, not '{s}'", .{name});
    }
    const data = seq.bytesOf(vm, v);
    assert(data.len <= std.math.maxInt(u32));
    assert(v.isRef());
    return data;
}

/// The optional bytes argument: None reads as null.
fn optBytes(vm: *Vm, v: Value) Err!?[]const u8 {
    if (v == .none) return null;
    const data = try bytesArg(vm, v);
    assert(v != .none);
    assert(data.len <= std.math.maxInt(u32));
    return data;
}

/// Raises an instance of the exception class `cls` with `msg` as its only argument.
pub fn raiseIn(vm: *Vm, cls: Value, msg: []const u8) Err {
    // The heap cell of an exception under any other class would break what reads that class.
    if (!object.isClass(vm, cls) or
        !object.isSubclass(vm, cls.asRef(), vm.class(.BaseException)))
    {
        return vm.raiseMsg(.TypeError, "an exception class is required");
    }
    assert(cls.isRef());
    const s = try text.newStr(vm, msg);
    const e = try object.newException(vm, cls.asRef(), &.{s});
    assert(object.isException(vm, e));
    return vm.throw(e);
}

/// Formats a message into a stack buffer and raises it as `cls`.
pub fn raiseInFmt(vm: *Vm, cls: Value, comptime fmt: []const u8, args: anytype) Err {
    var buf: [256]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
    assert(msg.len <= buf.len);
    assert(msg.len > 0);
    return raiseIn(vm, cls, msg);
}

/// The truth of a bool or int flag the Python module passed.
fn flag(v: Value) bool {
    if (v.isSmall()) return v.asSmall() != 0;
    return v == .true;
}

/// A non-negative int argument that fits `u64`, or TypeError.
fn u64Arg(vm: *Vm, v: Value) Err!u64 {
    const i = num.toI64(vm, v) orelse return vm.typeError("an int is required", .{});
    if (i < 0) return vm.raiseMsg(.ValueError, "a non-negative int is required");
    assert(i >= 0);
    assert(i <= std.math.maxInt(i64));
    return @intCast(i);
}

fn finishBytes(vm: *Vm, out: *const Buf) Err!Value {
    assert(out.items().len <= std.math.maxInt(u32));
    const v = try seq.newBytes(vm, out.items());
    assert(v.isRef());
    return v;
}

/// The value of a hexadecimal digit, or null.
fn hexValue(c: u8) ?u8 {
    const d: u8 = switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => return null,
    };
    assert(d < 16);
    assert(std.ascii.isHex(c));
    return d;
}

/// A set of bytes, as CPython's ignore cache keeps it.
const ByteSet = struct {
    bits: [256]bool = @splat(false),

    fn of(chars: ?[]const u8) ByteSet {
        var s: ByteSet = .{};
        const cs = chars orelse return s;
        for (cs) |c| s.bits[c] = true;
        assert(cs.len == 0 or s.bits[cs[0]]);
        assert(cs.len == 0 or s.bits[cs[cs.len - 1]]);
        return s;
    }

    fn has(s: *const ByteSet, c: u8) bool {
        comptime assert(@sizeOf(ByteSet) == 256);
        assert(c < s.bits.len);
        return s.bits[c];
    }
};

/// `bin_a2b_uu(Error, data)`: decodes one line of uuencoded data.
fn a2bUu(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "bin_a2b_uu", 2, 2);
    const data = try bytesArg(vm, a.at(1));
    if (data.len == 0) return raiseIn(vm, a.at(0), "Missing length byte");
    var bin_len: u32 = (data[0] -% ' ') & 0o77;
    assert(bin_len < 64);
    const out_v = try seq.newBytesLen(vm, bin_len);
    const out = seq.bytesOf(vm, out_v);
    var o: u32 = 0;
    var i: u32 = 1;
    var leftchar: u32 = 0;
    var leftbits: u5 = 0;
    while (bin_len > 0) : (i += 1) {
        var ch: u8 = if (i < data.len) data[i] else 0;
        if (ch == '\n' or ch == '\r' or i >= data.len) {
            ch = 0;
        } else {
            if (ch < ' ' or ch > ' ' + 64) return raiseIn(vm, a.at(0), "Illegal char");
            ch = (ch - ' ') & 0o77;
        }
        leftchar = (leftchar << 6) | ch;
        leftbits += 6;
        if (leftbits >= 8) {
            leftbits -= 8;
            out[o] = @truncate(leftchar >> leftbits);
            o += 1;
            leftchar &= (@as(u32, 1) << leftbits) - 1;
            bin_len -= 1;
        }
    }
    assert(o == out.len);
    assert(leftbits < 8);
    while (i < data.len) : (i += 1) {
        const ch = data[i];
        if (ch != ' ' and ch != ' ' + 64 and ch != '\n' and ch != '\r') {
            return raiseIn(vm, a.at(0), "Trailing garbage");
        }
    }
    return out_v;
}

/// `bin_b2a_uu(Error, data, backtick)`: uuencodes at most 45 bytes as one line.
fn b2aUu(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "bin_b2a_uu", 3, 3);
    const data = try bytesArg(vm, a.at(1));
    const backtick = flag(a.at(2));
    if (data.len > 45) return raiseIn(vm, a.at(0), "At most 45 bytes at once");
    var out = Buf.init(vm);
    defer out.deinit();
    try out.byte(if (backtick and data.len == 0) '`' else ' ' + @as(u8, @intCast(data.len)));
    var leftchar: u32 = 0;
    var leftbits: u5 = 0;
    var i: u32 = 0;
    while (i < data.len or leftbits != 0) : (i += 1) {
        leftchar = (leftchar << 8) | (if (i < data.len) data[i] else 0);
        leftbits += 8;
        while (leftbits >= 6) {
            const ch: u8 = @truncate((leftchar >> (leftbits - 6)) & 0x3f);
            leftbits -= 6;
            try out.byte(if (backtick and ch == 0) '`' else ch + ' ');
        }
        leftchar &= 0xff;
    }
    try out.byte('\n');
    assert(leftbits == 0);
    assert(out.items().len <= 2 + (data.len + 2) / 3 * 4);
    return finishBytes(vm, &out);
}

/// The decoding table of a 64-byte alphabet: 64 for the pad byte and 255 for a byte outside it.
fn reverseTable(alphabet: []const u8) [256]u8 {
    assert(alphabet.len == 64);
    var t: [256]u8 = @splat(255);
    for (alphabet, 0..) |c, i| t[c] = @intCast(i);
    t[base64_pad] = 64;
    assert(t[base64_pad] == 64);
    assert(t[alphabet[0]] == 0 or alphabet[0] == base64_pad);
    return t;
}

/// The options of one base64 decode, as `lib/binascii.py` settled them.
const Base64Options = struct {
    strict: bool,
    padded: bool,
    canonical: bool,
    table: [256]u8,
    ignore: ?ByteSet,

    fn ignored(o: *const Base64Options, c: u8) bool {
        const s = o.ignore orelse return false;
        assert(o.strict);
        assert(o.ignore != null);
        return s.has(c);
    }
};

/// `bin_a2b_base64(Error, data, strict, padded, alphabet, ignorechars, canonical)`.
fn a2bBase64(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "bin_a2b_base64", 7, 7);
    const data = try bytesArg(vm, a.at(1));
    const alphabet = try optBytes(vm, a.at(4)) orelse std_alphabet;
    if (alphabet.len != 64) return vm.raiseMsg(.ValueError, "alphabet must have length 64");
    const ignore = try optBytes(vm, a.at(5));
    const strict = flag(a.at(2));
    const opts: Base64Options = .{
        .strict = strict,
        .padded = flag(a.at(3)),
        .canonical = flag(a.at(6)),
        .table = reverseTable(alphabet),
        .ignore = if (strict and ignore != null and ignore.?.len > 0) ByteSet.of(ignore) else null,
    };
    assert(opts.table[base64_pad] == 64);
    assert(opts.ignore == null or opts.strict);
    try vm.charge(data.len / 16 + 1);
    var out = Buf.init(vm);
    defer out.deinit();
    if (try decodeBase64(data, &opts, &out)) |msg| {
        if (msg.len == 0) {
            const n = out.items().len / 3 * 4 + 1;
            return raiseInFmt(vm, a.at(0), "Invalid base64-encoded string: number of data " ++
                "characters ({d}) cannot be 1 more than a multiple of 4", .{n});
        }
        return raiseIn(vm, a.at(0), msg);
    }
    return finishBytes(vm, &out);
}

/// Decodes base64 into `out` as CPython's slow path does. Returns the message of the first
/// error, or an empty message for a lone trailing data character, or null on success.
fn decodeBase64(data: []const u8, o: *const Base64Options, out: *Buf) Err!?[]const u8 {
    var quad_pos: u8 = 0;
    var leftchar: u8 = 0;
    var pads: u32 = 0;
    for (data) |c| {
        if (o.padded and c == base64_pad) {
            pads += 1;
            if (quad_pos >= 2 and quad_pos + pads <= 4) continue;
            if (!o.strict or o.ignored(base64_pad)) continue;
            if (quad_pos == 1) break;
            if (quad_pos == 0 and out.items().len == 0) return "Leading padding not allowed";
            return "Excess padding not allowed";
        }
        const v = o.table[c];
        if (v >= 64) {
            if (o.strict and !o.ignored(c)) {
                if (c == base64_pad) return "Padding not allowed";
                return "Only base64 data is allowed";
            }
            continue;
        }
        if (pads != 0 and o.strict and !o.ignored(base64_pad)) {
            if (quad_pos + pads == 4) return "Excess data after padding";
            return "Discontinuous padding not allowed";
        }
        pads = 0;
        switch (quad_pos) {
            0 => leftchar = v,
            1 => {
                try out.byte((leftchar << 2) | (v >> 4));
                leftchar = v & 0x0f;
            },
            2 => {
                try out.byte((leftchar << 4) | (v >> 2));
                leftchar = v & 0x03;
            },
            else => {
                try out.byte((leftchar << 6) | v);
                leftchar = 0;
            },
        }
        quad_pos = (quad_pos + 1) % 4;
    }
    assert(quad_pos < 4);
    assert(leftchar < 64);
    if (quad_pos == 1) return "";
    if (o.padded and quad_pos != 0 and quad_pos + pads < 4) return "Incorrect padding";
    if (o.canonical and leftchar != 0) return "Non-zero padding bits";
    return null;
}

/// `bin_b2a_base64(data, padded, wrapcol, newline, alphabet)`: base64 with optional line
/// wrapping every `wrapcol` characters, rounded down to whole groups.
fn b2aBase64(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "bin_b2a_base64", 5, 5);
    const data = try bytesArg(vm, a.at(0));
    const padded = flag(a.at(1));
    var wrapcol = try u64Arg(vm, a.at(2));
    const alphabet = try optBytes(vm, a.at(4)) orelse std_alphabet;
    if (alphabet.len != 64) return vm.raiseMsg(.ValueError, "alphabet must have length 64");
    try vm.charge(data.len / 16 + 1);
    var enc = Buf.init(vm);
    defer enc.deinit();
    var i: u32 = 0;
    while (i + 3 <= data.len) : (i += 3) {
        const v = (@as(u32, data[i]) << 16) | (@as(u32, data[i + 1]) << 8) | data[i + 2];
        inline for (.{ 18, 12, 6, 0 }) |s| try enc.byte(alphabet[(v >> s) & 0x3f]);
    }
    const rest = data.len - i;
    assert(enc.items().len == i / 3 * 4);
    if (rest == 1) {
        const v: u32 = data[i];
        try enc.byte(alphabet[(v >> 2) & 0x3f]);
        try enc.byte(alphabet[(v << 4) & 0x3f]);
        if (padded) try enc.add("==");
    } else if (rest == 2) {
        const v = (@as(u32, data[i]) << 8) | data[i + 1];
        try enc.byte(alphabet[(v >> 10) & 0x3f]);
        try enc.byte(alphabet[(v >> 4) & 0x3f]);
        try enc.byte(alphabet[(v << 2) & 0x3f]);
        if (padded) try enc.byte(base64_pad);
    }
    assert(rest < 3);
    if (wrapcol != 0) wrapcol = if (wrapcol < 4) 4 else wrapcol / 4 * 4;
    assert(wrapcol % 4 == 0);
    if (wrapcol == 0 or enc.items().len <= wrapcol) {
        if (flag(a.at(3))) try enc.byte('\n');
        return finishBytes(vm, &enc);
    }
    var out = Buf.init(vm);
    defer out.deinit();
    try wrapLines(&out, enc.items(), wrapcol);
    if (flag(a.at(3))) try out.byte('\n');
    return finishBytes(vm, &out);
}

/// Copies `data` into `out` with a newline after every `width` bytes but the last line.
fn wrapLines(out: *Buf, data: []const u8, width: u64) Err!void {
    assert(width > 0);
    var i: u64 = 0;
    while (i < data.len) : (i += width) {
        if (i > 0) try out.byte('\n');
        const end = @min(data.len, i + width);
        try out.add(data[@intCast(i)..@intCast(end)]);
    }
    assert(out.items().len >= data.len);
}

/// `bin_a2b_hex(Error, data, ignorechars)`: decodes hex digits, skipping ignored bytes.
fn a2bHex(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "bin_a2b_hex", 3, 3);
    const data = try bytesArg(vm, a.at(1));
    const ignore = ByteSet.of(try optBytes(vm, a.at(2)));
    try vm.charge(data.len / 16 + 1);
    var out = Buf.init(vm);
    defer out.deinit();
    var high: ?u8 = null;
    for (data) |c| {
        const d = hexValue(c) orelse {
            if (!ignore.has(c)) return raiseIn(vm, a.at(0), "Non-hexadecimal digit found");
            continue;
        };
        if (high) |h| {
            try out.byte(h << 4 | d);
            high = null;
        } else high = d;
    }
    if (high != null) return raiseIn(vm, a.at(0), "Odd number of hexadecimal digits");
    assert(high == null);
    assert(out.items().len <= data.len / 2);
    return finishBytes(vm, &out);
}

/// `bin_crc32(data, crc)`: the CRC-32 of `data`, continuing from `crc`.
fn crc32(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "bin_crc32", 2, 2);
    const data = try bytesArg(vm, a.at(0));
    const start = try u64Arg(vm, a.at(1));
    if (start > std.math.maxInt(u32)) return vm.raiseMsg(.ValueError, "crc out of range");
    try vm.charge(data.len / 64 + 1);
    var c: std.hash.Crc32 = .{ .crc = @as(u32, @intCast(start)) ^ 0xffffffff };
    assert(c.final() == start);
    c.update(data);
    const r = c.final();
    assert(r <= std.math.maxInt(u32));
    return num.fromU64(vm, r);
}

/// `bin_crc_hqx(data, crc)`: the CRC-CCITT (XMODEM) of `data`, continuing from `crc`.
fn crcHqx(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "bin_crc_hqx", 2, 2);
    const data = try bytesArg(vm, a.at(0));
    const start = try u64Arg(vm, a.at(1));
    var crc: u16 = @truncate(start);
    assert(crc == start & 0xffff);
    try vm.charge(data.len / 64 + 1);
    for (data) |b| {
        crc ^= @as(u16, b) << 8;
        inline for (0..8) |_| {
            crc = if (crc & 0x8000 != 0) (crc << 1) ^ 0x1021 else crc << 1;
        }
    }
    assert(crc <= 0xffff);
    return Value.small(crc).?;
}

/// `bin_a2b_qp(data, header)`: decodes quoted-printable data.
fn a2bQp(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "bin_a2b_qp", 2, 2);
    const data = try bytesArg(vm, a.at(0));
    const header = flag(a.at(1));
    try vm.charge(data.len / 16 + 1);
    var out = Buf.init(vm);
    defer out.deinit();
    var i: u32 = 0;
    const n: u32 = @intCast(data.len);
    assert(n == data.len);
    while (i < n) {
        const c = data[i];
        i += 1;
        if (c == '_' and header) {
            try out.byte(' ');
            continue;
        }
        if (c != '=') {
            try out.byte(c);
            continue;
        }
        if (i >= n) break;
        if (data[i] == '\n' or data[i] == '\r') {
            if (data[i] != '\n') {
                while (i < n and data[i] != '\n') i += 1;
            }
            if (i < n) i += 1;
        } else if (data[i] == '=') {
            try out.byte('=');
            i += 1;
        } else if (i + 1 < n and hexValue(data[i]) != null and hexValue(data[i + 1]) != null) {
            try out.byte(hexValue(data[i]).? << 4 | hexValue(data[i + 1]).?);
            i += 2;
        } else {
            try out.byte('=');
        }
    }
    assert(out.items().len <= data.len);
    return finishBytes(vm, &out);
}

const max_line = 76;

/// The settings of one quoted-printable encode.
const QpOptions = struct { quotetabs: bool, istext: bool, header: bool, crlf: bool };

/// Whether `b2a_qp` encodes the byte at `i` as `=XX`.
fn qpNeedsQuote(data: []const u8, i: u32, linelen: u32, o: QpOptions) bool {
    assert(i < data.len);
    const c = data[i];
    const last = i + 1 == data.len;
    if (c > 126 or c == '=' or (o.header and c == '_')) return true;
    if (c == '.' and linelen == 0 and
        (last or data[i + 1] == '\n' or data[i + 1] == '\r' or data[i + 1] == 0)) return true;
    if (!o.istext and (c == '\r' or c == '\n')) return true;
    if ((c == '\t' or c == ' ') and last) return true;
    assert(c <= 126);
    return c < 33 and c != '\r' and c != '\n' and (o.quotetabs or (c != '\t' and c != ' '));
}

fn qpHex(out: *Buf, c: u8) Err!void {
    const digits = "0123456789ABCDEF";
    try out.byte('=');
    try out.byte(digits[c >> 4]);
    try out.byte(digits[c & 15]);
    assert(out.items().len >= 3);
    assert(out.items()[out.items().len - 3] == '=');
}

fn qpSoftBreak(out: *Buf, crlf: bool) Err!void {
    try out.byte('=');
    if (crlf) try out.byte('\r');
    try out.byte('\n');
    assert(out.items().len >= 2);
    assert(out.items()[out.items().len - 1] == '\n');
}

/// `bin_b2a_qp(data, quotetabs, istext, header)`: quoted-printable encoding.
fn b2aQp(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "bin_b2a_qp", 4, 4);
    const data = try bytesArg(vm, a.at(0));
    const nl = std.mem.indexOfScalar(u8, data, '\n');
    const o: QpOptions = .{
        .quotetabs = flag(a.at(1)),
        .istext = flag(a.at(2)),
        .header = flag(a.at(3)),
        .crlf = if (nl) |p| p > 0 and data[p - 1] == '\r' else false,
    };
    try vm.charge(data.len / 16 + 1);
    var out = Buf.init(vm);
    defer out.deinit();
    var i: u32 = 0;
    var linelen: u32 = 0;
    const n: u32 = @intCast(data.len);
    assert(n == data.len);
    while (i < n) {
        if (qpNeedsQuote(data, i, linelen, o)) {
            if (linelen + 3 >= max_line) {
                try qpSoftBreak(&out, o.crlf);
                linelen = 0;
            }
            try qpHex(&out, data[i]);
            i += 1;
            linelen += 3;
        } else if (o.istext and (data[i] == '\n' or
            (i + 1 < n and data[i] == '\r' and data[i + 1] == '\n')))
        {
            linelen = 0;
            const items = out.items();
            if (items.len > 0 and (items[items.len - 1] == ' ' or items[items.len - 1] == '\t')) {
                const ch = items[items.len - 1];
                out.list.items.len -= 1;
                try qpHex(&out, ch);
            }
            if (o.crlf) try out.byte('\r');
            try out.byte('\n');
            i += if (data[i] == '\r') 2 else 1;
        } else {
            if (i + 1 != n and data[i + 1] != '\n' and linelen + 1 >= max_line) {
                try qpSoftBreak(&out, o.crlf);
                linelen = 0;
            }
            linelen += 1;
            try out.byte(if (o.header and data[i] == ' ') '_' else data[i]);
            i += 1;
        }
    }
    assert(i >= n);
    return finishBytes(vm, &out);
}
