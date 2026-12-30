//! The `sed` command, as GNU sed 4.9 behaves: addresses and ranges, the editing commands,
//! `s` with its flags, basic and extended expressions, and in-place editing. GNU sed
//! manual, "sed scripts".
//!
//! A script parses once into a flat list of commands, where `{` and `b` hold the index
//! they jump to. Each input line runs through the list with a pattern space and a hold
//! space, and every loop is bounded by the input and the script's length.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const interp = @import("interp.zig");
const regex = @import("regex.zig");
const scan = @import("scan.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;

const Addr = union(enum) {
    line: u64,
    last,
    re: ?regex.Regex,
    step: struct { first: u64, step: u64 },
    plus: u64,
    tilde: u64,
};

const Cmd = struct {
    a1: ?Addr = null,
    a2: ?Addr = null,
    negate: bool = false,
    op: u8,
    text: Bytes = "",
    re: ?regex.Regex = null,
    replacement: Bytes = "",
    global: bool = false,
    print: u8 = 0,
    nth: u64 = 1,
    eval: bool = false,
    file: Bytes = "",
    target: u32 = 0,
    exit: u8 = 0,
    /// Whether a range is open, and the line that ends a `+N` or `~N` range.
    active: bool = false,
    end: u64 = 0,
    /// The width of an `l N` command.
    width: ?u64 = null,
};

/// The options of one `sed` command.
const Options = struct {
    quiet: bool = false,
    extended: bool = false,
    in_place: ?Bytes = null,
    separate: bool = false,
    null_data: bool = false,
    posix: bool = false,
    script: std.ArrayList(u8) = .empty,
    has_script: bool = false,
    files: std.ArrayList(Bytes) = .empty,
    /// The width `l` wraps at, which `-l N` sets. Zero and one never wrap.
    line_length: u64 = 70,
};

fn fail(sh: *Shell, comptime fmt: []const u8, args: anytype) u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const text = sh.alloc().print("sed: " ++ fmt ++ "\n", args) catch return 4;
    sh.write(2, text) catch {};
    return 1;
}

/// The parser of a script: the text, the commands so far, and the open blocks.
const Parser = struct {
    sh: *Shell,
    o: *const Options,
    src: Bytes,
    i: u32 = 0,
    cmds: std.ArrayList(Cmd) = .empty,
    blocks: std.ArrayList(u32) = .empty,
    last_re: ?regex.Regex = null,
    /// The message of a failure other than an unknown command.
    message: ?Bytes = null,

    fn peek(p: *Parser) u8 {
        assert(p.i <= p.src.len);
        assert(p.src.len <= max_len);
        return if (p.i < p.src.len) p.src[p.i] else 0;
    }

    fn skipSpace(p: *Parser) void {
        assert(p.i <= p.src.len);
        assert(p.src.len <= max_len);
        while (p.i < p.src.len and (p.src[p.i] == ' ' or p.src[p.i] == '\t')) p.i += 1;
    }

    fn number(p: *Parser) u64 {
        assert(p.i <= p.src.len);
        assert(p.src.len <= max_len);
        var n: u64 = 0;
        while (p.i < p.src.len and std.ascii.isDigit(p.src[p.i])) : (p.i += 1) {
            n = n *| 10 +| (p.src[p.i] - '0');
        }
        return n;
    }

    /// Reads text up to an unescaped delimiter. A newline written `\n` stays escaped.
    fn delimited(p: *Parser, delim: u8) Error!?Bytes {
        assert(p.i <= p.src.len);
        assert(p.src.len <= max_len);
        const a = p.sh.alloc();
        var out: std.ArrayList(u8) = .empty;
        while (p.i < p.src.len) : (p.i += 1) {
            const c = p.src[p.i];
            if (c == delim) {
                p.i += 1;
                return out.items;
            }
            if (c == '\\' and p.i + 1 < p.src.len) {
                p.i += 1;
                const n = p.src[p.i];
                if (n == delim and delim != '&') {
                    try out.append(a, n);
                    assert(out.items.len > 0);
                } else if (n == '\n') {
                    try out.appendSlice(a, "\\n");
                } else try out.appendSlice(a, &.{ '\\', n });
                continue;
            }
            if (c == '[' and delim != '[') {
                const end = bracketEnd(p.src, p.i);
                try out.appendSlice(a, p.src[p.i..end]);
                p.i = end - 1;
                continue;
            }
            try out.append(a, c);
        }
        return null;
    }

    fn compileRe(p: *Parser, text: Bytes, fold: bool) Error!?regex.Regex {
        assert(p.i <= p.src.len);
        assert(text.len <= max_len);
        if (text.len == 0) return null;
        const a = p.sh.alloc();
        const ere = if (p.o.extended) text else try regex.fromBasic(a, text);
        const translated = try escapes(a, ere, true);
        const options: regex.Options = .{ .fold = fold, .utf8 = utf8Locale(p.sh) };
        const re = regex.compileWith(a, translated, options) catch return error.Bad;
        p.last_re = re;
        return re;
    }

    fn address(p: *Parser) Error!?Addr {
        assert(p.i <= p.src.len);
        assert(p.src.len <= max_len);
        const c = p.peek();
        if (std.ascii.isDigit(c)) {
            const n = p.number();
            if (p.peek() == '~') {
                p.i += 1;
                return .{ .step = .{ .first = n, .step = p.number() } };
            }
            return .{ .line = n };
        }
        if (c == '$') {
            p.i += 1;
            return .last;
        }
        if (c == '/' or c == '\\') {
            p.i += 1;
            var delim: u8 = '/';
            if (c == '\\') {
                // A backslash that ends the script names no delimiter.
                if (p.i >= p.src.len) return error.Bad;
                delim = p.peek();
                p.i += 1;
            }
            const text = (try p.delimited(delim)) orelse return error.Bad;
            var fold = false;
            var multi = false;
            while (p.peek() == 'I' or p.peek() == 'M') : (p.i += 1) {
                fold = fold or p.peek() == 'I';
                multi = multi or p.peek() == 'M';
            }
            var re = try p.compileRe(text, fold);
            if (re) |*r| r.multiline = multi;
            return .{ .re = re };
        }
        return null;
    }
};

/// Whether the locale that LC_ALL, LC_CTYPE or LANG names, in that order, is UTF-8.
fn utf8Locale(sh: *Shell) bool {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    for ([_]Bytes{ "LC_ALL", "LC_CTYPE", "LANG" }) |name| {
        const v = sh.scalar(name) orelse continue;
        if (v.len == 0) continue;
        return std.ascii.findIgnoreCase(v, "utf-8") != null or
            std.ascii.findIgnoreCase(v, "utf8") != null;
    }
    return false;
}

fn bracketEnd(src: Bytes, open: u32) u32 {
    assert(src.len <= max_len);
    var i = open + 1;
    if (i < src.len and src[i] == '^') i += 1;
    if (i < src.len and src[i] == ']') i += 1;
    while (i < src.len) : (i += 1) {
        const class = i + 1 < src.len and std.mem.findScalar(u8, ":.=", src[i + 1]) != null;
        if (src[i] == '[' and class) {
            const close = std.mem.indexOfPos(u8, src, i + 2, &.{ src[i + 1], ']' }) orelse
                return @intCast(src.len);
            i = @intCast(close + 1);
            continue;
        }
        if (src[i] == ']') return i + 1;
    }
    return @intCast(src.len);
}

/// A byte an escape names and how many bytes after the backslash it spans.
const Escaped = struct { byte: u8, len: u32 };

/// Decodes the escape after a backslash at `text[at]`, as GNU sed's convert_number and
/// normalize_text read `\a`, `\f`, `\n`, `\r`, `\t`, `\v`, `\cX`, `\dNNN`, `\oNNN`
/// and `\xHH`. Returns null for any other escape.
fn escaped(text: Bytes, at: u32) ?Escaped {
    assert(at < text.len);
    assert(text.len <= max_len);
    const simple: ?u8 = switch (text[at]) {
        'a' => 7,
        'f' => 12,
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        'v' => 11,
        else => null,
    };
    if (simple) |b| return .{ .byte = b, .len = 1 };
    if (text[at] == 'c' and at + 1 < text.len) {
        return .{ .byte = std.ascii.toUpper(text[at + 1]) ^ 0x40, .len = 2 };
    }
    const base: u8, const most: u32 = switch (text[at]) {
        'd' => .{ 10, 3 },
        'o' => .{ 8, 3 },
        'x' => .{ 16, 2 },
        else => return null,
    };
    var value: u32 = 0;
    var k: u32 = 0;
    while (k < most and at + 1 + k < text.len) : (k += 1) {
        const digit = std.fmt.charToDigit(text[at + 1 + k], base) catch break;
        value = value * base + digit;
    }
    if (k == 0) return null;
    return .{ .byte = @truncate(value), .len = 1 + k };
}

/// Turns the escapes of an expression or a `y` string into the bytes they name.
fn escapes(a: Allocator, text: Bytes, expression: bool) Error!Bytes {
    assert(text.len <= max_len);
    if (std.mem.findScalar(u8, text, '\\') == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var i: u32 = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\' and i + 1 < text.len) {
            const e = escaped(text, i + 1) orelse {
                try out.appendSlice(a, text[i .. i + 2]);
                i += 1;
                continue;
            };
            i += e.len;
            // GNU sed reads a produced operator as the operator, but keeps a backslash.
            if (expression and e.byte == '\\') try out.append(a, '\\');
            try out.append(a, e.byte);
            continue;
        }
        try out.append(a, text[i]);
        assert(out.items.len > 0);
    }
    return out.items;
}

/// Parses the script. Returns null after a message, with the exit status in `status`.
fn parseScript(sh: *Shell, o: *const Options, status: *u8) Error!?[]Cmd {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var p: Parser = .{ .sh = sh, .o = o, .src = o.script.items };
    for (0..p.src.len + 1) |_| {
        while (p.i < p.src.len and std.mem.findScalar(u8, " \t\n;", p.src[p.i]) != null) p.i += 1;
        if (p.i >= p.src.len) break;
        assert(p.i < p.src.len);
        if (!(parseOne(&p) catch |e| switch (e) {
            error.Bad => false,
            else => return e,
        })) {
            const message = p.message orelse "unknown command";
            _ = fail(sh, "-e expression #1, char {d}: {s}", .{ p.i, message });
            return null;
        }
    }
    if (p.blocks.items.len > 0) {
        _ = fail(sh, "-e expression #1, char 0: unmatched `{{'", .{});
        return null;
    }
    try resolveLabels(sh, p.cmds.items) orelse {
        status.* = 4;
        return null;
    };
    return p.cmds.items;
}

fn resolveLabels(sh: *Shell, cmds: []Cmd) Error!?void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    for (cmds) |*c| {
        if (c.op != 'b' and c.op != 't' and c.op != 'T') continue;
        if (c.text.len == 0) {
            c.target = @intCast(cmds.len);
            continue;
        }
        const at = for (cmds, 0..) |d, k| {
            if (d.op == ':' and std.mem.eql(u8, d.text, c.text)) break k;
        } else {
            // GNU sed's check_final_program panics, which exits 4.
            _ = fail(sh, "can't find label for jump to `{s}'", .{c.text});
            return null;
        };
        c.target = @intCast(at);
    }
}

fn parseOne(p: *Parser) Error!bool {
    assert(p.i <= p.src.len);
    assert(p.src.len <= max_len);
    var cmd: Cmd = .{ .op = 0 };
    cmd.a1 = try p.address();
    if (cmd.a1 != null and p.peek() == ',') {
        p.i += 1;
        if (p.peek() == '+' or p.peek() == '~') {
            const plus = p.peek() == '+';
            p.i += 1;
            const n = p.number();
            cmd.a2 = if (plus) .{ .plus = n } else .{ .tilde = n };
        } else cmd.a2 = (try p.address()) orelse return false;
    }
    p.skipSpace();
    if (p.peek() == '!') {
        cmd.negate = true;
        p.i += 1;
        p.skipSpace();
        if (p.peek() == '!') {
            p.i += 1;
            p.message = "multiple `!'s";
            return false;
        }
    }
    if (p.i >= p.src.len) return false;
    assert(p.i < p.src.len);
    cmd.op = p.src[p.i];
    p.i += 1;
    // GNU sed's compile.c refuses addresses that a command cannot take.
    if (cmd.a1 != null) p.message = switch (cmd.op) {
        '#' => "comments don't accept any addresses",
        ':' => ": doesn't want any addresses",
        'q', 'Q' => if (cmd.a2 != null) "command only uses one address" else null,
        else => null,
    };
    if (p.message != null) return false;
    return finishCmd(p, &cmd);
}

fn finishCmd(p: *Parser, cmd: *Cmd) Error!bool {
    assert(p.i <= p.src.len);
    assert(p.src.len <= max_len);
    const a = p.sh.alloc();
    switch (cmd.op) {
        '{' => try p.blocks.append(a, @intCast(p.cmds.items.len)),
        '}' => {
            const open = p.blocks.pop() orelse return false;
            p.cmds.items[open].target = @intCast(p.cmds.items.len);
            return true;
        },
        '=', 'd', 'D', 'g', 'G', 'h', 'H', 'n', 'N', 'p', 'P', 'x', 'z', 'F' => {},
        'l' => {
            p.skipSpace();
            if (std.ascii.isDigit(p.peek())) cmd.width = p.number();
        },
        'q', 'Q' => {
            p.skipSpace();
            cmd.exit = @truncate(p.number());
        },
        'a', 'i', 'c' => cmd.text = try textArg(p),
        ':' => {
            p.skipSpace();
            cmd.text = label(p);
            if (cmd.text.len == 0) return false;
            assert(cmd.text.len != 0);
        },
        'b', 't', 'T' => {
            p.skipSpace();
            cmd.text = label(p);
        },
        'r', 'R', 'w', 'W' => cmd.file = fileArg(p),
        'e' => cmd.text = fileArg(p),
        's' => return parseSubst(p, cmd),
        'y' => return parseY(p, cmd),
        '#' => {
            while (p.i < p.src.len and p.src[p.i] != '\n') p.i += 1;
            return true;
        },
        else => return false,
    }
    const plain = std.mem.findScalar(u8, "=dDgGhHnNpPxzFqQl", cmd.op) != null;
    if (plain and !commandEnd(p)) return false;
    try p.cmds.append(a, cmd.*);
    return true;
}

/// Whether only blanks stand before the end of a command. Otherwise sets GNU sed's message.
fn commandEnd(p: *Parser) bool {
    assert(p.i <= p.src.len);
    assert(p.src.len <= max_len);
    p.skipSpace();
    if (p.i >= p.src.len or std.mem.findScalar(u8, "\n;}#", p.src[p.i]) != null) return true;
    p.i += 1;
    p.message = "extra characters after command";
    return false;
}

fn label(p: *Parser) Bytes {
    assert(p.i <= p.src.len);
    assert(p.src.len <= max_len);
    const start = p.i;
    while (p.i < p.src.len and p.src[p.i] != '\n' and p.src[p.i] != ';') p.i += 1;
    return std.mem.trim(u8, p.src[start..p.i], " \t");
}

fn fileArg(p: *Parser) Bytes {
    assert(p.i <= p.src.len);
    assert(p.src.len <= max_len);
    p.skipSpace();
    const start = p.i;
    while (p.i < p.src.len and p.src[p.i] != '\n') p.i += 1;
    return p.src[start..p.i];
}

/// Reads the text of `a`, `i` or `c`: GNU's one-line form or the `\` newline form.
fn textArg(p: *Parser) Error!Bytes {
    assert(p.i <= p.src.len);
    assert(p.src.len <= max_len);
    const a = p.sh.alloc();
    p.skipSpace();
    if (p.peek() == '\\') {
        p.i += 1;
        if (p.peek() == '\n') p.i += 1;
        // GNU's read_text takes a second backslash as the text's first byte and ends the
        // text at the newline after it, so the text is one newline and the next line is a
        // command.
        const lone = p.peek() == '\\' and p.i + 1 < p.src.len and p.src[p.i + 1] == '\n';
        if (lone and p.src[p.i - 1] == '\\') {
            p.i += 1;
            return "";
        }
    }
    var out: std.ArrayList(u8) = .empty;
    while (p.i < p.src.len) : (p.i += 1) {
        const c = p.src[p.i];
        if (c == '\n') break;
        if (c == '\\' and p.i + 1 < p.src.len) {
            p.i += 1;
            try out.append(a, p.src[p.i]);
            assert(out.items.len > 0);
            continue;
        }
        try out.append(a, c);
    }
    return out.items;
}

fn parseSubst(p: *Parser, cmd: *Cmd) Error!bool {
    assert(p.i <= p.src.len);
    assert(p.src.len <= max_len);
    const a = p.sh.alloc();
    if (p.i >= p.src.len) return false;
    assert(p.i < p.src.len);
    const delim = p.src[p.i];
    p.i += 1;
    const pattern = (try p.delimited(delim)) orelse return false;
    const repl_start = p.i;
    var repl: std.ArrayList(u8) = .empty;
    while (p.i < p.src.len and p.src[p.i] != delim) : (p.i += 1) {
        if (p.src[p.i] == '\\' and p.i + 1 < p.src.len) {
            p.i += 1;
            const n = p.src[p.i];
            if (n == delim) try repl.append(a, delim) else try repl.appendSlice(a, &.{ '\\', n });
            continue;
        }
        try repl.append(a, p.src[p.i]);
    }
    _ = repl_start;
    if (p.i >= p.src.len) return false;
    p.i += 1;
    cmd.replacement = repl.items;
    var fold = false;
    var multi = false;
    while (p.i < p.src.len) : (p.i += 1) {
        const c = p.src[p.i];
        switch (c) {
            'g' => cmd.global = true,
            'p' => cmd.print += 1,
            'i', 'I' => fold = true,
            'm', 'M' => multi = true,
            'e' => cmd.eval = true,
            'w' => {
                p.i += 1;
                cmd.file = fileArg(p);
                break;
            },
            '0'...'9' => {
                cmd.nth = p.number();
                p.i -= 1;
            },
            else => break,
        }
    }
    cmd.re = try p.compileRe(pattern, fold);
    if (cmd.re) |*r| r.multiline = multi;
    if (cmd.re == null and p.last_re == null) return error.Bad;
    const groups = (cmd.re orelse p.last_re.?).groups;
    var k: u32 = 0;
    while (k + 1 < cmd.replacement.len) : (k += 1) {
        if (cmd.replacement[k] != '\\') continue;
        k += 1;
        const c = cmd.replacement[k];
        if (c < '1' or c > '9' or c - '0' <= groups) continue;
        p.message = try a.print("invalid reference \\{c} on `s' command's RHS", .{c});
        return false;
    }
    try p.cmds.append(a, cmd.*);
    return true;
}

fn parseY(p: *Parser, cmd: *Cmd) Error!bool {
    assert(p.i <= p.src.len);
    assert(p.src.len <= max_len);
    if (p.i >= p.src.len) return false;
    assert(p.i < p.src.len);
    const delim = p.src[p.i];
    p.i += 1;
    const from = try escapes(p.sh.alloc(), (try p.delimited(delim)) orelse return false, false);
    const to = try escapes(p.sh.alloc(), (try p.delimited(delim)) orelse return false, false);
    const from_len = std.unicode.utf8CountCodepoints(from) catch from.len;
    const to_len = std.unicode.utf8CountCodepoints(to) catch to.len;
    if (from_len != to_len) {
        const text = "-e expression #1, char {d}: strings for `y' command are different lengths";
        _ = fail(p.sh, text, .{p.i});
        return error.Bad;
    }
    cmd.text = from;
    cmd.replacement = to;
    try p.cmds.append(p.sh.alloc(), cmd.*);
    return true;
}

/// One input stream: its lines, and whether its last line ended without a newline. The
/// script finds the lines one at a time as it reads them, so one that quits early never
/// splits the rest.
const Input = struct {
    /// The lines, each but the last followed by the delimiter.
    body: Bytes = "",
    /// The number of lines in `body`.
    count: u32 = 0,
    /// The offset of the next line to read.
    at: u32 = 0,
    bare_end: bool,
    name: Bytes,
    /// The first line of each file in a joined stream, for `F`.
    bounds: []const Bound = &.{},
    /// The volume file `body` grows from as lines are needed, when the input reads lazily.
    lazy: ?*Lazy = null,
};

/// A volume file read in chunks as the script needs lines, so a script that quits early
/// reads no further. Each chunk lands in `raw`, which the size at open reserves untouched,
/// since a borrowed chunk lasts only until the next volume request.
const Lazy = struct {
    full: Bytes,
    offset: u32 = 0,
    raw: std.ArrayList(u8),
    done: bool = false,

    const chunk_bytes = 128 << 10;

    fn open(sh: *Shell, full: Bytes) Error!Lazy {
        assert(full.len > 0);
        const reply = sh.stat(sh.alloc(), full) orelse return error.NotFound;
        const size: u32 = @intCast(@max(reply.count, 1));
        const buf = sh.alloc().rawAlloc(size, .@"1", @returnAddress()) orelse
            return error.OutOfMemory;
        assert(size > 0);
        return .{ .full = full, .raw = .initBuffer(buf[0..size]) };
    }

    /// Reads the next chunk, or marks the end.
    fn load(l: *Lazy, sh: *Shell) Error!void {
        assert(!l.done);
        assert(l.offset == l.raw.items.len);
        const data = try sh.readRange(l.full, l.offset, chunk_bytes);
        try l.raw.appendSlice(sh.alloc(), data);
        l.offset += @intCast(data.len);
        l.done = data.len < chunk_bytes;
    }
};

/// Where a file starts in a joined stream.
const Bound = struct { line: u32, name: Bytes };

/// A file that `R` reads one line at a time.
const Reader = struct { path: Bytes, data: Bytes, pos: u32 = 0 };

/// The state of a run over one input stream.
const Exec = struct {
    sh: *Shell,
    o: *const Options,
    cmds: []Cmd,
    input: Input,
    pos: u32 = 0,
    lineno: u64 = 0,
    out: *std.ArrayList(u8),
    /// The command's standard output, which `w /dev/stdout` writes to.
    stdout: *std.ArrayList(u8),
    pattern: std.ArrayList(u8) = .empty,
    /// The buffer `s` builds the next pattern space in, swapped with `pattern`, so a long
    /// input reuses two buffers instead of taking one per line.
    spare: std.ArrayList(u8) = .empty,
    /// The spans of the last match, reused by every search of `s`.
    spans: []?regex.Span = &.{},
    hold: std.ArrayList(u8) = .empty,
    queue: std.ArrayList(u8) = .empty,
    last_re: ?regex.Regex = null,
    replaced: bool = false,
    quit: ?u8 = null,
    writes: *std.ArrayList(Write),
    delim: u8 = '\n',
    /// The last output lacked its newline, which the next output writes first.
    missing: bool = false,
    readers: std.ArrayList(Reader) = .empty,

    fn isLast(x: *Exec) Error!bool {
        assert(x.sh.frames.items.len <= interp.max_frames);
        assert(x.pattern.items.len <= max_len);
        const l = x.input.lazy orelse return x.pos >= x.input.count;
        // A line starts at `at` when a byte lies there. The last line ended at or past it.
        while (!l.done and x.input.at >= l.raw.items.len) try l.load(x.sh);
        return x.input.at >= l.raw.items.len;
    }

    fn emit(x: *Exec, text: Bytes, newline: bool) Error!void {
        assert(x.sh.frames.items.len <= interp.max_frames);
        assert(text.len <= max_len);
        const a = x.sh.alloc();
        // GNU sed's output_missing_newline ends a bare last line before more output.
        if (x.missing) try x.out.append(a, x.delim);
        try x.out.appendSlice(a, text);
        if (newline) try x.out.append(a, x.delim);
        x.missing = !newline;
    }

    /// The name of the file the current line came from.
    fn fileName(x: *const Exec) Bytes {
        assert(x.pos <= x.input.count);
        assert(x.input.bounds.len <= x.input.count + 1);
        var name = x.input.name;
        for (x.input.bounds) |b| if (b.line < x.pos) {
            name = b.name;
        };
        return name;
    }

    /// Prints the pattern space, without the newline the last input line lacked.
    fn emitPattern(x: *Exec) Error!void {
        assert(x.sh.frames.items.len <= interp.max_frames);
        assert(x.pattern.items.len <= max_len);
        const last = try x.isLast();
        const bare = if (x.input.lazy) |l|
            last and l.raw.items.len > 0 and l.raw.items[l.raw.items.len - 1] != x.delim
        else
            last and x.input.bare_end;
        try x.emit(x.pattern.items, !bare);
    }
};

/// The text a `w` command collects for one file, written when sed ends.
const Write = struct { path: Bytes, data: std.ArrayList(u8) = .empty };

fn matchAddr(x: *Exec, addr: Addr) Error!bool {
    assert(x.sh.frames.items.len <= interp.max_frames);
    assert(x.pattern.items.len <= max_len);
    return switch (addr) {
        .line => |n| x.lineno == n,
        .last => try x.isLast(),
        .re => |r| blk: {
            const re = r orelse x.last_re orelse return false;
            x.last_re = re;
            break :blk (try regex.search(x.sh.alloc(), re, x.pattern.items)) != null;
        },
        .step => |st| if (st.step == 0)
            x.lineno == st.first
        else
            x.lineno >= st.first and (x.lineno - st.first) % st.step == 0,
        .plus, .tilde => false,
    };
}

fn selected(x: *Exec, cmd: *Cmd) Error!bool {
    assert(x.sh.frames.items.len <= interp.max_frames);
    assert(x.pattern.items.len <= max_len);
    const hit = try selectRange(x, cmd);
    return hit != cmd.negate;
}

fn selectRange(x: *Exec, cmd: *Cmd) Error!bool {
    assert(x.sh.frames.items.len <= interp.max_frames);
    assert(x.pattern.items.len <= max_len);
    const a1 = cmd.a1 orelse return true;
    const a2 = cmd.a2 orelse return matchAddr(x, a1);
    if (cmd.active) {
        const done = switch (a2) {
            .line => |n| x.lineno >= n,
            .plus, .tilde => x.lineno >= cmd.end,
            else => try matchAddr(x, a2),
        };
        if (done) cmd.active = false;
        if (a2 == .line and x.lineno > a2.line) return matchAddr(x, a1);
        return true;
    }
    // Address 0 opens the range before the first line, and only there.
    const zero = a1 == .line and a1.line == 0;
    if (zero and x.lineno != 1) return false;
    if (!zero and !try matchAddr(x, a1)) return false;
    cmd.active = true;
    switch (a2) {
        .line => |n| if (n <= x.lineno) {
            cmd.active = false;
        },
        .plus => |n| {
            cmd.end = x.lineno +| n;
            if (n == 0) cmd.active = false;
        },
        .tilde => |n| {
            cmd.end = if (n == 0) x.lineno else if (n > x.lineno) n else (x.lineno + n - 1) / n * n;
            if (cmd.end <= x.lineno) cmd.active = false;
        },
        .last => if (try x.isLast()) {
            cmd.active = false;
        },
        else => if (zero and try matchAddr(x, a2)) {
            cmd.active = false;
        },
    }
    return true;
}

fn caseApply(a: Allocator, out: *std.ArrayList(u8), text: Bytes, mode: u8, once: *u8) Error!void {
    assert(text.len <= max_len);
    for (text) |c| {
        var ch = c;
        const how = if (once.* != 0) once.* else mode;
        if (how == 'u' or how == 'U') ch = std.ascii.toUpper(ch);
        if (how == 'l' or how == 'L') ch = std.ascii.toLower(ch);
        once.* = 0;
        try out.append(a, ch);
        assert(out.items.len > 0);
    }
}

fn replacement(
    x: *Exec,
    out: *std.ArrayList(u8),
    repl: Bytes,
    caps: []const ?regex.Span,
) Error!void {
    assert(repl.len <= max_len);
    assert(caps.len <= max_len);
    const a = x.sh.alloc();
    const s = x.pattern.items;
    var mode: u8 = 0;
    var once: u8 = 0;
    var i: u32 = 0;
    while (i < repl.len) : (i += 1) {
        const c = repl[i];
        if (c == '&') {
            const span = caps[0].?;
            try caseApply(a, out, s[span.start..span.end], mode, &once);
            continue;
        }
        if (c != '\\' or i + 1 >= repl.len) {
            try caseApply(a, out, &.{c}, mode, &once);
            continue;
        }
        i += 1;
        const n = repl[i];
        switch (n) {
            '0'...'9' => {
                const g = n - '0';
                if (g < caps.len) if (caps[g]) |span| {
                    try caseApply(a, out, s[span.start..span.end], mode, &once);
                };
            },
            'L', 'U' => mode = n,
            'E' => mode = 0,
            'l', 'u' => once = n,
            else => if (escaped(repl, i)) |e| {
                try out.append(a, e.byte);
                i += e.len - 1;
            } else try caseApply(a, out, &.{n}, mode, &once),
        }
    }
}

fn substitute(x: *Exec, cmd: *const Cmd) Error!bool {
    assert(x.sh.frames.items.len <= interp.max_frames);
    assert(x.pattern.items.len <= max_len);
    const a = x.sh.alloc();
    const re = cmd.re orelse x.last_re orelse return false;
    x.last_re = re;
    const s = x.pattern.items;
    const out = &x.spare;
    out.clearRetainingCapacity();
    if (x.spans.len < re.groups + 1) x.spans = try a.alloc(?regex.Span, re.groups + 1);
    const caps = x.spans[0 .. re.groups + 1];
    var from: u32 = 0;
    var copied: u32 = 0;
    var count: u64 = 0;
    var prev_end: ?u32 = null;
    var done = false;
    while (from <= s.len) {
        if (!try regex.searchInto(a, re, s, from, caps)) break;
        const span = caps[0].?;
        if (span.start == span.end and prev_end != null and span.start == prev_end.?) {
            from = span.start + 1;
            continue;
        }
        count += 1;
        if (count >= cmd.nth) {
            try out.appendSlice(a, s[copied..span.start]);
            try replacement(x, out, cmd.replacement, caps);
            copied = span.end;
            done = true;
            if (!cmd.global) break;
        }
        prev_end = span.end;
        from = if (span.end == span.start) span.end + 1 else span.end;
    }
    if (!done) return false;
    try out.appendSlice(a, s[copied..]);
    std.mem.swap(std.ArrayList(u8), &x.pattern, &x.spare);
    if (cmd.eval) try runPattern(x);
    return true;
}

/// Runs the pattern space as a command and replaces it with the output, less one final
/// newline, as `e` and the `e` flag of `s` do.
fn runPattern(x: *Exec) Error!void {
    assert(x.sh.frames.items.len <= interp.max_frames);
    assert(x.pattern.items.len <= max_len);
    const a = x.sh.alloc();
    const r = try x.sh.runSync(a, x.pattern.items, "");
    const out = r.stdout;
    const trimmed = if (out.len > 0 and out[out.len - 1] == '\n') out[0 .. out.len - 1] else out;
    x.pattern = .empty;
    try x.pattern.appendSlice(a, trimmed);
}

fn transliterate(x: *Exec, cmd: *const Cmd) void {
    assert(x.sh.frames.items.len <= interp.max_frames);
    assert(x.pattern.items.len <= max_len);
    for (x.pattern.items) |*c| {
        if (std.mem.findScalar(u8, cmd.text, c.*)) |k| c.* = cmd.replacement[k];
    }
}

fn listLine(x: *Exec, cmd: *const Cmd) Error!void {
    assert(x.sh.frames.items.len <= interp.max_frames);
    assert(x.pattern.items.len <= max_len);
    const a = x.sh.alloc();
    const wrap = cmd.width orelse x.o.line_length;
    const limit: u64 = if (wrap <= 1) std.math.maxInt(u64) else wrap - 1;
    var line: std.ArrayList(u8) = .empty;
    var width: u32 = 0;
    for (x.pattern.items) |c| {
        const piece = switch (c) {
            '\\' => "\\\\",
            '\x07' => "\\a",
            '\x08' => "\\b",
            '\x0c' => "\\f",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            '\x0b' => "\\v",
            else => if (c < 0x20 or c >= 0x7f) try a.print("\\{o:0>3}", .{c}) else &[_]u8{c},
        };
        if (width + piece.len > limit) {
            try line.appendSlice(a, "\\\n");
            width = 0;
        }
        try line.appendSlice(a, piece);
        assert(line.items.len >= piece.len);
        width += @intCast(piece.len);
    }
    try line.appendSlice(a, "$");
    try x.emit(line.items, true);
}

fn writeTo(x: *Exec, path: Bytes, text: Bytes) Error!void {
    assert(path.len <= max_len);
    assert(text.len <= max_len);
    const a = x.sh.alloc();
    if (std.mem.eql(u8, path, "/dev/stdout")) {
        // Under `-i` the output goes to the file, and /dev/stdout still names sed's stdout.
        try x.stdout.appendSlice(a, text);
        return x.stdout.append(a, x.delim);
    }
    if (std.mem.eql(u8, path, "/dev/stderr")) {
        try x.sh.write(2, try a.print("{s}\n", .{text}));
        return;
    }
    for (x.writes.items) |*w| if (std.mem.eql(u8, w.path, path)) {
        try w.data.appendSlice(a, text);
        assert(w.data.items.len >= text.len);
        try w.data.append(a, '\n');
        return;
    };
    var w: Write = .{ .path = path };
    try w.data.appendSlice(a, text);
    try w.data.append(a, '\n');
    try x.writes.append(a, w);
}

/// What a command tells the cycle to do next.
const Flow = enum { next, end_print, end_quiet, restart, quit };

fn step(x: *Exec, pc: *u32) Error!Flow {
    assert(x.sh.frames.items.len <= interp.max_frames);
    assert(x.pattern.items.len <= max_len);
    const cmd = &x.cmds[pc.*];
    if (!try selected(x, cmd)) {
        pc.* = if (cmd.op == '{') cmd.target else pc.* + 1;
        return .next;
    }
    pc.* += 1;
    const a = x.sh.alloc();
    switch (cmd.op) {
        '{', ':' => {},
        '=' => try x.emit(try a.print("{d}", .{x.lineno}), true),
        'a' => {
            try x.queue.appendSlice(a, cmd.text);
            assert(x.queue.items.len >= cmd.text.len);
            try x.queue.append(a, '\n');
        },
        'i' => try x.emit(cmd.text, true),
        'c' => {
            if (cmd.a2 == null or !cmd.active or cmd.negate) try x.emit(cmd.text, true);
            return .end_quiet;
        },
        'b' => pc.* = cmd.target,
        't', 'T' => if (x.replaced == (cmd.op == 't')) {
            x.replaced = false;
            pc.* = cmd.target;
        },
        'd' => return .end_quiet,
        'D' => {
            const nl = std.mem.findScalar(u8, x.pattern.items, '\n') orelse return .end_quiet;
            const rest = try a.dupe(u8, x.pattern.items[nl + 1 ..]);
            x.pattern = .empty;
            try x.pattern.appendSlice(a, rest);
            return .restart;
        },
        'g' => x.pattern = try x.hold.clone(a),
        'G' => {
            try x.pattern.append(a, '\n');
            try x.pattern.appendSlice(a, x.hold.items);
        },
        'h' => x.hold = try x.pattern.clone(a),
        'H' => {
            try x.hold.append(a, '\n');
            try x.hold.appendSlice(a, x.pattern.items);
        },
        'x' => std.mem.swap(std.ArrayList(u8), &x.pattern, &x.hold),
        'z' => x.pattern = .empty,
        else => return step2(x, cmd),
    }
    return .next;
}

fn step2(x: *Exec, cmd: *const Cmd) Error!Flow {
    assert(x.sh.frames.items.len <= interp.max_frames);
    assert(x.pattern.items.len <= max_len);
    const a = x.sh.alloc();
    switch (cmd.op) {
        'l' => try listLine(x, cmd),
        'e' => if (cmd.text.len == 0) try runPattern(x) else {
            // The command's output goes out at once, before the pattern space.
            const r = try x.sh.runSync(a, cmd.text, "");
            if (x.missing) try x.out.append(a, x.delim);
            x.missing = false;
            try x.out.appendSlice(a, r.stdout);
        },
        'p' => try x.emitPattern(),
        'P' => {
            const nl = std.mem.findScalar(u8, x.pattern.items, '\n') orelse x.pattern.items.len;
            try x.emit(x.pattern.items[0..nl], true);
        },
        'n' => {
            if (try x.isLast()) return if (x.o.posix) .end_quiet else .end_print;
            if (!x.o.quiet) try x.emitPattern();
            try flushQueue(x);
            try readLine(x, false);
        },
        'N' => {
            if (try x.isLast()) return if (x.o.posix) .end_quiet else .end_print;
            try readLine(x, true);
        },
        'q' => {
            x.quit = cmd.exit;
            return .quit;
        },
        'Q' => {
            x.quit = cmd.exit;
            return .end_quiet;
        },
        's' => if (try substitute(x, cmd)) {
            x.replaced = true;
            if (cmd.print > 0) try x.emitPattern();
            if (cmd.file.len > 0) try writeTo(x, cmd.file, x.pattern.items);
        },
        'y' => transliterate(x, cmd),
        'w' => try writeTo(x, cmd.file, x.pattern.items),
        'W' => {
            const nl = std.mem.findScalar(u8, x.pattern.items, '\n') orelse x.pattern.items.len;
            try writeTo(x, cmd.file, x.pattern.items[0..nl]);
        },
        'r' => {
            const data = x.sh.readPath(a, cmd.file) catch "";
            try x.queue.appendSlice(a, data);
            assert(x.queue.items.len >= data.len);
        },
        'F' => try x.emit(x.fileName(), true),
        'R' => try readOne(x, cmd.file),
        else => unreachable,
    }
    return .next;
}

/// Queues the next line of `path` for `R`, which reads nothing past its end.
fn readOne(x: *Exec, path: Bytes) Error!void {
    assert(path.len <= max_len);
    assert(x.readers.items.len <= max_len);
    const a = x.sh.alloc();
    const r = for (x.readers.items) |*r| {
        if (std.mem.eql(u8, r.path, path)) break r;
    } else blk: {
        const data = x.sh.readPath(a, path) catch "";
        try x.readers.append(a, .{ .path = path, .data = data });
        break :blk &x.readers.items[x.readers.items.len - 1];
    };
    if (r.pos >= r.data.len) return;
    const end = std.mem.findScalarPos(u8, r.data, r.pos, '\n') orelse r.data.len;
    try x.queue.appendSlice(a, r.data[r.pos..end]);
    try x.queue.append(a, '\n');
    r.pos = @intCast(@min(end + 1, r.data.len));
}

fn readLine(x: *Exec, append: bool) Error!void {
    assert(x.sh.frames.items.len <= interp.max_frames);
    const a = x.sh.alloc();
    assert(x.pos < x.input.count);
    const in = &x.input;
    if (in.lazy) |l| while (!l.done and
        std.mem.findScalarPos(u8, l.raw.items, in.at, x.delim) == null) try l.load(x.sh);
    if (in.lazy) |l| in.body = l.raw.items;
    const found = std.mem.findScalarPos(u8, in.body, in.at, x.delim);
    const end: u32 = @intCast(found orelse in.body.len);
    const line = in.body[in.at..end];
    in.at = end + 1;
    x.pos += 1;
    x.lineno += 1;
    if (append) {
        try x.pattern.append(a, '\n');
    } else x.pattern.clearRetainingCapacity();
    try x.pattern.appendSlice(a, line);
}

fn flushQueue(x: *Exec) Error!void {
    assert(x.sh.frames.items.len <= interp.max_frames);
    assert(x.pattern.items.len <= max_len);
    if (x.queue.items.len == 0) return;
    if (x.missing) try x.out.append(x.sh.alloc(), x.delim);
    x.missing = false;
    try x.out.appendSlice(x.sh.alloc(), x.queue.items);
    x.queue = .empty;
}

/// Runs the script over one input stream.
fn runStream(x: *Exec) Error!void {
    assert(x.sh.frames.items.len <= interp.max_frames);
    assert(x.pattern.items.len <= max_len);
    var restart = false;
    const bound = x.cmds.len * 64 + 1024;
    while (restart or !(try x.isLast())) {
        if (!restart) try readLine(x, false);
        restart = false;
        x.replaced = false;
        var pc: u32 = 0;
        var flow: Flow = .end_print;
        var steps: u32 = 0;
        while (pc < x.cmds.len) : (steps += 1) {
            if (steps > bound * (x.input.count + 1)) return error.Limit;
            flow = try step(x, &pc);
            if (flow != .next) break;
        } else flow = .end_print;
        if ((flow == .end_print or flow == .quit) and !x.o.quiet) try x.emitPattern();
        try flushQueue(x);
        if (flow == .restart) restart = x.pattern.items.len > 0 or !(try x.isLast());
        if (flow == .restart and x.pattern.items.len == 0) restart = false;
        if (x.quit != null) return;
        assert(x.quit == null);
    }
}

/// The name `-i SUFFIX` keeps the original under: the file's name with SUFFIX added, or
/// SUFFIX with each `*` replaced by the file's base name, in the file's directory.
fn backupName(a: Allocator, path: Bytes, suffix: Bytes) Error!Bytes {
    assert(path.len > 0);
    assert(suffix.len > 0);
    if (std.mem.findScalar(u8, suffix, '*') == null) return a.print("{s}{s}", .{ path, suffix });
    const slash = std.mem.findScalarLast(u8, path, '/');
    const dir = if (slash) |k| path[0 .. k + 1] else "";
    const base = if (slash) |k| path[k + 1 ..] else path;
    const name = try std.mem.replaceOwned(u8, a, suffix, "*", base);
    return std.mem.concat(a, u8, &.{ dir, name });
}

fn split(data: Bytes, delim: u8, name: Bytes) Input {
    assert(data.len <= max_len);
    assert(name.len <= max_len);
    if (data.len == 0) return .{ .bare_end = false, .name = name };
    const ends = data[data.len - 1] == delim;
    const body = if (ends) data[0 .. data.len - 1] else data;
    return .{
        .body = body,
        .count = scan.count(body, delim) + 1,
        .bare_end = !ends,
        .name = name,
    };
}

fn parseArgs(sh: *Shell, argv: []const Bytes, o: *Options) Error!?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const a = sh.alloc();
    var i: u32 = 1;
    var operands = false;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (operands or arg.len < 2 or arg[0] != '-') {
            if (!o.has_script) {
                try o.script.appendSlice(a, arg);
                assert(o.script.items.len >= arg.len);
                o.has_script = true;
            } else try o.files.append(a, arg);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            operands = true;
            continue;
        }
        const next: ?Bytes = if (i + 1 < argv.len) argv[i + 1] else null;
        // psh's D016 takes BSD's `-i ''` and `-i .bak` when a script follows the suffix,
        // also after switches in the same word, as `-Ei ''`.
        const switches = arg.len >= 2 and arg[0] == '-' and arg[arg.len - 1] == 'i' and
            std.mem.findNone(u8, arg[1 .. arg.len - 1], "nErsuz") == null;
        if (switches and i + 2 < argv.len) {
            const word = next.?;
            if (word.len == 0 or word[0] == '.') {
                if (arg.len > 2) _ = (try option(sh, o, arg[0 .. arg.len - 1], null)).?;
                o.in_place = word;
                i += 1;
                continue;
            }
        }
        const used = (try option(sh, o, arg, next)) orelse return 1;
        i += used;
    }
    if (!o.has_script) {
        const text = "Usage: sed [OPTION]... {script-only-if-no-other-script} [input-file]...\n\n";
        try sh.write(2, text);
        return 1;
    }
    return null;
}

fn addScript(sh: *Shell, o: *Options, text: Bytes) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const a = sh.alloc();
    if (o.has_script) try o.script.append(a, '\n');
    try o.script.appendSlice(a, text);
    o.has_script = true;
}

/// Reads one long option. Returns the number of extra arguments it took, or null after an
/// error.
fn longOption(sh: *Shell, o: *Options, arg: Bytes, next: ?Bytes) Error!?u32 {
    assert(arg.len > 2);
    assert(std.mem.startsWith(u8, arg, "--"));
    const eq = std.mem.findScalar(u8, arg, '=');
    const name = arg[2 .. eq orelse arg.len];
    assert(name.len <= arg.len);
    const value = if (eq) |e| arg[e + 1 ..] else null;
    const taken: u32 = if (value == null) 1 else 0;
    const eql = std.mem.eql;
    if (eql(u8, name, "quiet") or eql(u8, name, "silent")) {
        o.quiet = true;
    } else if (eql(u8, name, "regexp-extended")) {
        o.extended = true;
    } else if (eql(u8, name, "separate")) {
        o.separate = true;
    } else if (eql(u8, name, "null-data")) {
        o.null_data = true;
    } else if (eql(u8, name, "posix")) {
        o.posix = true;
    } else if (eql(u8, name, "line-length")) {
        const text = value orelse next orelse return null;
        o.line_length = std.fmt.parseInt(u64, text, 10) catch 70;
        return taken;
    } else if (eql(u8, name, "in-place")) {
        o.in_place = value orelse "";
    } else if (eql(u8, name, "expression")) {
        try addScript(sh, o, value orelse next orelse return null);
        return taken;
    } else if (eql(u8, name, "file")) {
        const path = value orelse next orelse return null;
        try addScript(sh, o, try scriptFile(sh, path) orelse return null);
        return taken;
    } else if (!ignoredLong(name)) {
        _ = fail(sh, "unknown option -- '{s}'", .{name});
        return null;
    }
    return 0;
}

/// Reads one option. Returns the number of extra arguments it took, or null after an error.
fn option(sh: *Shell, o: *Options, arg: Bytes, next: ?Bytes) Error!?u32 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    if (std.mem.startsWith(u8, arg, "--")) return longOption(sh, o, arg, next);
    var k: u32 = 1;
    while (k < arg.len) : (k += 1) {
        const c = arg[k];
        switch (c) {
            'n' => o.quiet = true,
            'E', 'r' => o.extended = true,
            's' => o.separate = true,
            'z' => o.null_data = true,
            'u' => {},
            'i' => {
                o.in_place = arg[k + 1 ..];
                return 0;
            },
            'l' => {
                const attached = k + 1 < arg.len;
                const v = if (attached) arg[k + 1 ..] else next orelse {
                    _ = fail(sh, "option requires an argument -- '{c}'", .{c});
                    return null;
                };
                o.line_length = std.fmt.parseInt(u64, v, 10) catch {
                    _ = fail(sh, "invalid line length: {s}", .{v});
                    return null;
                };
                return if (attached) 0 else 1;
            },
            'e', 'f' => {
                const attached = k + 1 < arg.len;
                const v = if (attached) arg[k + 1 ..] else next orelse {
                    _ = fail(sh, "option requires an argument -- '{c}'", .{c});
                    return null;
                };
                const text = if (c == 'e') v else try scriptFile(sh, v) orelse return null;
                try addScript(sh, o, text);
                return if (attached) 0 else 1;
            },
            else => {
                _ = fail(sh, "invalid option -- '{c}'", .{c});
                return null;
            },
        }
    }
    return 0;
}

fn ignoredLong(name: Bytes) bool {
    assert(name.len <= max_len);
    const names = [_]Bytes{ "debug", "unbuffered", "sandbox", "follow-symlinks" };
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn scriptFile(sh: *Shell, path: Bytes) Error!?Bytes {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const stdin = std.mem.eql(u8, path, "-");
    const data = (if (stdin) sh.takeInput() else sh.readPath(sh.alloc(), path)) catch {
        _ = fail(sh, "couldn't open file {s}: No such file or directory", .{path});
        return null;
    };
    return std.mem.trimEnd(u8, data, "\n");
}

/// Runs the script over one file on its own, as `-s` and `-i` do, and writes an edited
/// file back under `-i`.
fn runSeparate(x: *Exec, f: Bytes, data: Bytes) Error!void {
    assert(f.len > 0);
    assert(data.len <= max_len);
    const a = x.sh.alloc();
    x.input = split(data, x.delim, f);
    x.pos = 0;
    // Each separate file counts its lines from one.
    x.lineno = 0;
    const suffix = x.o.in_place orelse return runStream(x);
    const saved = x.out;
    var file_out: std.ArrayList(u8) = .empty;
    x.out = &file_out;
    defer x.out = saved;
    try runStream(x);
    if (suffix.len > 0) _ = x.sh.fileOp(.put, try backupName(a, f, suffix), data) catch {};
    _ = x.sh.fileOp(.put, f, file_out.items) catch {};
}

/// The `sed` tool.
pub fn sed(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(argv.len > 0);
    const a = sh.alloc();
    var o: Options = .{};
    if (try parseArgs(sh, argv, &o)) |status| return status;
    // A script whose first line is `#n` alone runs as `-n` does.
    const script = o.script.items;
    if (std.mem.startsWith(u8, script, "#n") and (script.len == 2 or script[2] == '\n')) {
        o.quiet = true;
    }
    var refused: u8 = 1;
    const cmds = (try parseScript(sh, &o, &refused)) orelse return refused;
    var out: std.ArrayList(u8) = .empty;
    var writes: std.ArrayList(Write) = .empty;
    for (cmds) |c| if ((c.op == 'w' or c.op == 'W') and c.file.len > 0) {
        if (!std.mem.startsWith(u8, c.file, "/dev/")) try writes.append(a, .{ .path = c.file });
    };
    const delim: u8 = if (o.null_data) 0 else '\n';
    var status: u8 = 0;
    if (o.files.items.len == 0 and o.in_place != null) {
        _ = fail(sh, "no input files", .{});
        return 4;
    }
    if (o.files.items.len == 0) try o.files.append(a, "-");
    const each = o.in_place != null or o.separate;
    var joined: std.ArrayList(u8) = .empty;
    var bounds: std.ArrayList(Bound) = .empty;
    var lines: u32 = 0;
    var x: Exec = .{
        .sh = sh,
        .o = &o,
        .cmds = cmds,
        .input = .{ .bare_end = false, .name = "-" },
        .out = &out,
        .stdout = &out,
        .writes = &writes,
        .delim = delim,
    };
    const stdin = o.files.items.len == 1 and std.mem.eql(u8, o.files.items[0], "-");
    const lazy_file = if (each or o.files.items.len != 1 or stdin) null else sh.volumeFile(
        a,
        o.files.items[0],
    );
    if (lazy_file) |full| {
        // One volume file runs as its lines are read, in chunks from the volume.
        var lazy = try Lazy.open(sh, full);
        x.input = .{ .bare_end = false, .name = "-", .lazy = &lazy };
        // Each line holds at least one byte, so the size bounds the count for the step limit.
        x.input.count = @intCast(@min(@as(u64, lazy.raw.capacity) + 1, std.math.maxInt(u32)));
        try bounds.append(a, .{ .line = 0, .name = o.files.items[0] });
        x.input.bounds = bounds.items;
        try runStream(&x);
        x.input.lazy = null;
    } else for (o.files.items) |f| {
        const data = (if (std.mem.eql(u8, f, "-")) sh.takeInput() else sh.readPath(a, f)) catch {
            _ = fail(sh, "can't read {s}: No such file or directory", .{f});
            status = 2;
            continue;
        };
        if (!each and o.files.items.len == 1) {
            // One input runs as it is read, without a joined copy.
            x.input = split(data, delim, "-");
            try bounds.append(a, .{ .line = 0, .name = f });
            x.input.bounds = bounds.items;
            try runStream(&x);
            break;
        }
        if (!each) {
            try bounds.append(a, .{ .line = lines, .name = f });
            lines += scan.count(data, delim);
            if (data.len > 0 and data[data.len - 1] != delim) lines += 1;
            try joined.appendSlice(a, data);
            assert(joined.items.len >= data.len);
            if (data.len > 0 and data[data.len - 1] != delim) try joined.append(a, delim);
            x.input.bare_end = data.len > 0 and data[data.len - 1] != delim;
            continue;
        }
        try runSeparate(&x, f, data);
        if (x.quit != null) break;
    }
    if (!each and o.files.items.len > 1 and x.quit == null) {
        const bare = x.input.bare_end;
        x.input = split(joined.items, delim, "-");
        x.input.bare_end = bare;
        x.input.bounds = bounds.items;
        try runStream(&x);
    }
    for (writes.items) |w| _ = sh.fileOp(.put, w.path, w.data.items) catch {};
    try sh.write(1, out.items);
    return x.quit orelse status;
}
