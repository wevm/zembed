//! Conditional expressions: the `test` and `[` builtins and the `[[ ]]` command. bash 5.3
//! Reference Manual, sections 3.2.5.2 and 6.4.
//!
//! `test` follows POSIX's rules by argument count before its general grammar. `[[ ]]`
//! expands its operands without splitting or pathnames, matches `==` against a pattern and
//! `=~` against an extended regular expression. Both evaluate with an explicit operand and
//! operator stack, as a shunting-yard parser does, so nesting needs no recursion.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const syntax = @import("syntax.zig");
const glob = @import("glob.zig");
const expand = @import("expand.zig");
const regex = @import("regex.zig");
const interp = @import("interp.zig");
const jobs = @import("jobs.zig");
const files = @import("files");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Shell = interp.Shell;

pub const Error = interp.Error;

fn eql(a: Bytes, b: Bytes) bool {
    assert(a.len <= max_len);
    assert(b.len <= max_len);
    return std.mem.eql(u8, a, b);
}

const unary_ops = std.StaticStringMap(void).initComptime(.{
    .{"-a"}, .{"-b"}, .{"-c"}, .{"-d"}, .{"-e"}, .{"-f"}, .{"-g"}, .{"-h"}, .{"-k"}, .{"-p"},
    .{"-r"}, .{"-s"}, .{"-t"}, .{"-u"}, .{"-w"}, .{"-x"}, .{"-G"}, .{"-L"}, .{"-N"}, .{"-O"},
    .{"-S"}, .{"-z"}, .{"-n"}, .{"-o"}, .{"-v"}, .{"-R"},
});

const binary_ops = std.StaticStringMap(void).initComptime(.{
    .{"="},   .{"=="},  .{"!="},  .{"<"},   .{">"},   .{"-eq"}, .{"-ne"}, .{"-lt"}, .{"-le"},
    .{"-gt"}, .{"-ge"}, .{"-ef"}, .{"-nt"}, .{"-ot"}, .{"=~"},
});

pub fn isUnary(op: Bytes) bool {
    assert(op.len <= max_len);
    return unary_ops.has(op);
}

pub fn isBinary(op: Bytes) bool {
    assert(op.len <= max_len);
    return binary_ops.has(op);
}

/// Evaluates a unary file or string test for the command `name`, which messages carry.
pub fn unary(sh: *Shell, name: Bytes, op: Bytes, arg: Bytes) Error!bool {
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    assert(op.len == 2);
    switch (op[1]) {
        'z' => return arg.len == 0,
        'n' => return arg.len != 0,
        'o' => return optionSet(sh, arg),
        'v' => return isSet(sh, arg),
        'R' => {
            const v = sh.env.vars.get(arg) orelse return false;
            return v.attrs.nameref and !v.attrs.unset;
        },
        't' => {
            // No descriptor is a terminal, and the operand must name one (test.c).
            _ = std.fmt.parseInt(i64, std.mem.trim(u8, arg, " \t\n"), 10) catch {
                sh.report("{s}: {s}: integer expected", .{ name, arg });
                return error.Bad;
            };
            return false;
        },
        else => {},
    }
    // A file test of the empty string names no file.
    if (arg.len == 0) return false;
    if (std.mem.startsWith(u8, arg, "/dev/") and std.mem.findScalar(u8, "aeprw", op[1]) != null) {
        if (std.mem.startsWith(u8, arg, "/dev/fd/") or sh.openFd(arg) != null) {
            return fdTest(sh.openFd(arg) orelse return false, op[1]);
        }
    }
    switch (op[1]) {
        'c' => return std.mem.eql(u8, arg, "/dev/null") or std.mem.eql(u8, arg, "/dev/zero") or
            std.mem.eql(u8, arg, "/dev/urandom") or std.mem.eql(u8, arg, "/dev/random"),
        'a', 'e' => return sh.exists(a, arg),
        'f' => return sh.exists(a, arg) and !sh.isDir(a, arg),
        'd' => return sh.isDir(a, arg),
        's' => {
            if (arg.len == 0 or !sh.exists(a, arg)) return false;
            if (sh.isDir(a, arg)) return true;
            const data = sh.readPath(a, arg) catch return false;
            return data.len > 0;
        },
        'O', 'G' => return sh.exists(a, arg),
        'h', 'L' => {
            const l = sh.lstat(a, arg) orelse return false;
            return l.meta.mode & files.mode_type == files.mode_link;
        },
        'p' => if (jobs.fifo(sh, arg) catch null != null) return true,
        else => {},
    }
    const st = sh.stat(a, arg) orelse return false;
    const mode = st.meta.mode;
    return switch (op[1]) {
        'r' => mode & 0o444 != 0,
        'w' => mode & 0o222 != 0,
        'x' => mode & 0o111 != 0,
        'N' => st.meta.mtime > st.meta.atime,
        'k' => mode & 0o1000 != 0,
        'u' => mode & 0o4000 != 0,
        'g' => mode & 0o2000 != 0,
        'p' => mode & files.mode_type == 0o010000,
        'S' => mode & files.mode_type == 0o140000,
        'b' => mode & files.mode_type == 0o060000,
        else => false,
    };
}

/// A file test of a descriptor that `/dev/fd/N` names, which exists while it is open.
fn fdTest(open: interp.Open, op: u8) bool {
    assert(op != 0);
    assert(std.mem.findScalar(u8, "aeprw", op) != null);
    return switch (op) {
        'r' => open != .out,
        'w' => open != .in,
        'p' => open == .in and open.in.pipe,
        else => true,
    };
}

/// `-nt` and `-ot`: a file is newer than a missing one, as bash's test compares.
fn newer(sh: *Shell, l: Bytes, r: Bytes) bool {
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    const x = sh.stat(a, l) orelse return false;
    const y = sh.stat(a, r) orelse return true;
    assert(x.meta.mode != 0);
    return x.meta.mtime > y.meta.mtime;
}

/// `-ef`: the same file, through links or under two names of one hard-linked file.
fn sameFile(sh: *Shell, l: Bytes, r: Bytes) Error!bool {
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    const x = sh.stat(a, l) orelse return false;
    const y = sh.stat(a, r) orelse return false;
    if (eql(x.path, y.path)) return true;
    if (x.whole or y.whole or x.meta.nlink < 2) return false;
    assert(!x.whole);
    return std.meta.eql(x.meta, y.meta) and x.count == y.count;
}

fn optionSet(sh: *Shell, name: Bytes) bool {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const o = sh.env.options;
    inline for (.{
        "errexit", "nounset", "xtrace",   "pipefail",    "noglob",     "noclobber", "allexport",
        "verbose", "noexec",  "posix",    "braceexpand", "hashall",    "errtrace",  "functrace",
        "keyword", "onecmd",  "physical", "notify",      "privileged", "monitor",   "histexpand",
        "history", "emacs",   "vi",
    }) |field| if (eql(name, field)) return @field(o, field);
    return eql(name, "interactive-comments");
}

fn isSet(sh: *Shell, raw: Bytes) Error!bool {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var name = raw;
    var key: ?Bytes = null;
    if (std.mem.findScalar(u8, raw, '[')) |open| if (raw[raw.len - 1] == ']') {
        name = raw[0..open];
        key = raw[open + 1 .. raw.len - 1];
    };
    if (name.len == 0) return false;
    if (name.len == 1 or std.ascii.isDigit(name[0])) {
        if (std.fmt.parseInt(
            u32,
            name,
            10,
        )) |n| return n == 0 or n <= sh.env.positional.items.len else |_| {}
    }
    // A nameref to an element names a variable called `arr[2]`, which never exists.
    if (key == null and sh.resolveRef(name).key != null) return false;
    if (key) |k| key = try sh.subscriptKey(sh.alloc(), name, k);
    const v = try sh.lookupVar(sh.alloc(), name, key);
    if (key) |k| if (eql(k, "@") or eql(k, "*")) return v.list.len > 0;
    return v.set;
}

fn integer(sh: *Shell, text: Bytes, name: Bytes) Error!i64 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(name.len > 0);
    if (eql(name, "[[")) return sh.arith(sh.alloc(), text);
    const t = std.mem.trim(u8, text, " \t\n");
    return std.fmt.parseInt(i64, t, 10) catch {
        sh.report("{s}: {s}: integer expected", .{ name, text });
        return error.Bad;
    };
}

/// Evaluates a binary test for the command `name`, which messages carry. `[[` evaluates
/// numeric operands as arithmetic.
pub fn binary(sh: *Shell, op: Bytes, l: Bytes, r: Bytes, name: Bytes) Error!bool {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    if (eql(op, "=") or eql(op, "==")) return eql(l, r);
    if (eql(op, "!=")) return !eql(l, r);
    if (eql(op, "<")) return std.mem.order(u8, l, r) == .lt;
    if (eql(op, ">")) return std.mem.order(u8, l, r) == .gt;
    if (eql(op, "-ef")) return sameFile(sh, l, r);
    if (eql(op, "-nt")) return newer(sh, l, r);
    if (eql(op, "-ot")) return newer(sh, r, l);
    const x = try integer(sh, l, name);
    const y = try integer(sh, r, name);
    if (eql(op, "-eq")) return x == y;
    if (eql(op, "-ne")) return x != y;
    if (eql(op, "-lt")) return x < y;
    if (eql(op, "-le")) return x <= y;
    if (eql(op, "-gt")) return x > y;
    return x >= y;
}

/// Runs `test ARGS` and returns its status: 0 true, 1 false, 2 for an error.
pub fn testArgs(sh: *Shell, name: Bytes, argv: []const Bytes) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var args = argv;
    if (eql(name, "[")) {
        if (args.len == 0 or !eql(args[args.len - 1], "]")) {
            sh.report("[: missing `]'", .{});
            return 2;
        }
        args = args[0 .. args.len - 1];
    }
    const result = posix(sh, name, args) catch |e| switch (e) {
        error.Bad => return 2,
        else => |x| return x,
    };
    return @intFromBool(!result);
}

fn posix(sh: *Shell, name: Bytes, args: []const Bytes) Error!bool {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    switch (args.len) {
        0 => return false,
        1 => return args[0].len > 0,
        2 => return posix2(sh, name, args[0], args[1]),
        3 => {
            if (isBinary(args[1]) and !eql(args[1], "=~")) return binary(
                sh,
                args[1],
                args[0],
                args[2],
                name,
            );
            if (eql(args[1], "-a")) return args[0].len > 0 and args[2].len > 0;
            if (eql(args[1], "-o")) return args[0].len > 0 or args[2].len > 0;
            if (eql(args[0], "!")) return !try posix2(sh, name, args[1], args[2]);
            if (eql(args[0], "(") and eql(args[2], ")")) return args[1].len > 0;
        },
        4 => if (eql(args[0], "!")) {
            const inner = try general(sh, name, args[1..]);
            return !inner;
        },
        else => {},
    }
    return general(sh, name, args);
}

/// Evaluates a test of two arguments: a negated string or a unary operator and its operand.
fn posix2(sh: *Shell, name: Bytes, first: Bytes, second: Bytes) Error!bool {
    assert(first.len <= max_len);
    assert(second.len <= max_len);
    if (eql(first, "!")) return second.len == 0;
    if (isUnary(first)) return unary(sh, name, first, second);
    sh.report("{s}: {s}: unary operator expected", .{ name, first });
    return error.Bad;
}

const Op = enum(u8) { not, @"and", @"or", lparen };

fn prec(op: Op) u8 {
    return switch (op) {
        .not => 3,
        .@"and" => 2,
        .@"or" => 1,
        .lparen => 0,
    };
}

/// A shunting-yard evaluator over boolean operands.
const Machine = struct {
    values: [64]bool = undefined,
    nvalues: u32 = 0,
    ops: [64]Op = undefined,
    nops: u32 = 0,

    fn value(m: *Machine, v: bool) Error!void {
        assert(m.nvalues <= m.values.len);
        assert(m.nops <= m.ops.len);
        if (m.nvalues >= m.values.len) return error.Limit;
        m.values[m.nvalues] = v;
        m.nvalues += 1;
    }

    fn apply(m: *Machine, op: Op) Error!void {
        assert(m.nvalues <= m.values.len);
        assert(m.nops <= m.ops.len);
        if (op == .not) {
            if (m.nvalues < 1) return error.Bad;
            m.values[m.nvalues - 1] = !m.values[m.nvalues - 1];
            return;
        }
        if (m.nvalues < 2) return error.Bad;
        const r = m.values[m.nvalues - 1];
        const l = m.values[m.nvalues - 2];
        m.nvalues -= 1;
        m.values[m.nvalues - 1] = if (op == .@"and") l and r else l or r;
    }

    fn operator(m: *Machine, op: Op) Error!void {
        assert(m.nvalues <= m.values.len);
        assert(m.nops <= m.ops.len);
        if (op != .not and op != .lparen) {
            while (m.nops > 0 and m.ops[m.nops - 1] != .lparen and prec(
                m.ops[m.nops - 1],
            ) >= prec(op)) {
                m.nops -= 1;
                try m.apply(m.ops[m.nops]);
            }
        }
        if (m.nops >= m.ops.len) return error.Limit;
        m.ops[m.nops] = op;
        m.nops += 1;
    }

    fn close(m: *Machine) Error!void {
        assert(m.nvalues <= m.values.len);
        assert(m.nops <= m.ops.len);
        while (m.nops > 0 and m.ops[m.nops - 1] != .lparen) {
            m.nops -= 1;
            try m.apply(m.ops[m.nops]);
        }
        if (m.nops == 0) return error.Bad;
        m.nops -= 1;
    }

    fn finish(m: *Machine) Error!bool {
        assert(m.nvalues <= m.values.len);
        assert(m.nops <= m.ops.len);
        while (m.nops > 0) {
            m.nops -= 1;
            if (m.ops[m.nops] == .lparen) return error.Bad;
            try m.apply(m.ops[m.nops]);
        }
        if (m.nvalues != 1) return error.Bad;
        return m.values[0];
    }
};

fn general(sh: *Shell, name: Bytes, args: []const Bytes) Error!bool {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var m: Machine = .{};
    // `-a` and `-o` join two operands, so after an operator they are operands themselves.
    var operand = true;
    var i: u32 = 0;
    while (i < args.len) {
        const arg = args[i];
        const rest: u32 = @intCast(args.len - i);
        const was_operand = operand;
        operand = eql(arg, "!") or eql(arg, "(") or
            (!was_operand and (eql(arg, "-a") or eql(arg, "-o")));
        if (eql(arg, "!")) {
            m.operator(.not) catch |e| return badOr(sh, name, e, arg);
            i += 1;
        } else if (eql(arg, "(")) {
            m.operator(.lparen) catch |e| return badOr(sh, name, e, arg);
            i += 1;
        } else if (eql(arg, ")")) {
            m.close() catch return syntaxError(sh, name, arg);
            i += 1;
        } else if (eql(arg, "-a") and !was_operand) {
            m.operator(.@"and") catch |e| return badOr(sh, name, e, arg);
            i += 1;
        } else if (eql(arg, "-o") and !was_operand) {
            m.operator(.@"or") catch |e| return badOr(sh, name, e, arg);
            i += 1;
        } else if (rest >= 3 and isBinary(args[i + 1]) and !eql(args[i + 1], "=~")) {
            try m.value(try binary(sh, args[i + 1], arg, args[i + 2], name));
            i += 3;
        } else if (rest >= 2 and isUnary(arg)) {
            try m.value(try unary(sh, name, arg, args[i + 1]));
            i += 2;
        } else {
            if (rest >= 2 and !eql(
                args[i + 1],
                "-a",
            ) and !eql(args[i + 1], "-o") and !eql(args[i + 1], ")")) {
                sh.report("{s}: {s}: binary operator expected", .{ name, args[i + 1] });
                return error.Bad;
            }
            try m.value(arg.len > 0);
            i += 1;
        }
    }
    return m.finish() catch syntaxError(sh, name, if (args.len > 0) args[args.len - 1] else "");
}

/// Reports a malformed expression as a syntax error and passes other errors on.
fn badOr(sh: *Shell, name: Bytes, e: Error, arg: Bytes) Error {
    assert(arg.len <= max_len);
    if (e != error.Bad) return e;
    assert(e == error.Bad);
    return syntaxError(sh, name, arg);
}

fn syntaxError(sh: *Shell, name: Bytes, arg: Bytes) Error {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(name.len > 0);
    sh.report("{s}: {s}: unexpected argument", .{ name, arg });
    return error.Bad;
}

fn condOp(m: *Machine, raw: Bytes) Error!void {
    assert(m.nvalues <= m.values.len);
    assert(raw.len <= max_len);
    if (eql(raw, "!")) return m.operator(.not);
    if (eql(raw, "(")) return m.operator(.lparen);
    if (eql(raw, ")")) return m.close();
    if (eql(raw, "&&")) return m.operator(.@"and");
    return m.operator(.@"or");
}

/// Evaluates `[[ ... ]]` and returns its status: 0 true, 1 false, 2 for an error.
pub fn condition(sh: *Shell, subs: []const interp.Sub, tokens: []const syntax.CondToken) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const a = sh.alloc();
    var m: Machine = .{};
    var trace: std.ArrayList(Bytes) = .empty;
    try trace.append(a, "[[");
    assert(trace.items.len > 0);
    var i: u32 = 0;
    while (i < tokens.len) {
        const t = tokens[i];
        if (t.op) {
            condOp(&m, t.word.raw) catch return 2;
            try trace.append(a, t.word.raw);
            i += 1;
            continue;
        }
        const raw = t.word.raw;
        const rest: u32 = @intCast(tokens.len - i);
        // A unary operator takes the next word as its operand first, as bash's parser does.
        const operand = rest >= 2 and (!tokens[i + 1].op or eql(tokens[i + 1].word.raw, "!"));
        if (operand and isUnary(raw)) {
            const arg = try expand.string(sh, a, subs, tokens[i + 1].word.raw, .{});
            try trace.appendSlice(a, &.{ raw, arg });
            try m.value(unary(sh, "[[", raw, arg) catch return 2);
            i += 2;
        } else if (rest >= 3 and !tokens[i + 1].op and isBinary(tokens[i + 1].word.raw)) {
            const op = tokens[i + 1].word.raw;
            const l = try expand.string(sh, a, subs, raw, .{});
            const r_raw = tokens[i + 2].word.raw;
            try trace.appendSlice(a, &.{ l, op });
            const result = binaryCond(sh, subs, op, l, r_raw, &trace) catch |e| switch (e) {
                error.Bad => return 2,
                else => |x| return x,
            };
            try m.value(result);
            i += 3;
        } else {
            const v = try expand.string(sh, a, subs, raw, .{});
            try trace.append(a, v);
            try m.value(v.len > 0);
            i += 1;
        }
    }
    try trace.append(a, "]]");
    if (sh.env.options.xtrace) try sh.trace(trace.items);
    const result = m.finish() catch return 2;
    return @intFromBool(!result);
}

fn binaryCond(
    sh: *Shell,
    subs: []const interp.Sub,
    op: Bytes,
    l: Bytes,
    r_raw: Bytes,
    trace: *std.ArrayList(Bytes),
) Error!bool {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const a = sh.alloc();
    if (eql(op, "==") or eql(op, "=") or eql(op, "!=")) {
        const f = try expand.field(sh, a, subs, r_raw, .{ .mode = .pattern });
        try trace.append(a, f.bytes.items);
        assert(trace.items.len > 0);
        const q = try a.alloc(bool, f.bytes.items.len);
        for (f.flags.items, q) |flag, *b| b.* = flag & expand.quoted != 0;
        const pat = try glob.compileIn(a, f.bytes.items, q, .{
            .extglob = true,
            .bytes = expand.globMode(sh).bytes,
        });
        const hit = try glob.matches(a, pat, l, sh.env.options.nocasematch);
        return if (eql(op, "!=")) !hit else hit;
    }
    if (eql(op, "=~")) {
        const f = try expand.field(sh, a, subs, r_raw, .{ .mode = .pattern });
        try trace.append(a, f.bytes.items);
        return regexMatch(sh, l, f);
    }
    const r = try expand.string(sh, a, subs, r_raw, .{});
    try trace.append(a, r);
    return binary(sh, op, l, r, "[[");
}

/// The glibc regcomp error for a repetition with nothing before it or a malformed interval,
/// which bash's `=~` reports where grep's extended syntax reads the brace as a literal.
fn regexError(src: Bytes) ?Bytes {
    assert(src.len <= max_len);
    const preceding = "Invalid preceding regular expression";
    var atom = false;
    var i: u32 = 0;
    while (i < src.len) : (i += 1) {
        switch (src[i]) {
            '\\' => {
                i += 1;
                atom = true;
            },
            '[' => {
                i = bracketEnd(src, i);
                atom = true;
            },
            '(', '|', '^' => atom = false,
            '*', '+', '?' => if (!atom) return preceding,
            '{' => {
                if (!atom) return preceding;
                const close = std.mem.findScalarPos(u8, src, i, '}') orelse return "Unmatched \\{";
                const body = src[i + 1 .. close];
                const comma = std.mem.findScalar(u8, body, ',');
                const digits = std.mem.indexOfNone(u8, body, "0123456789,") == null;
                const one = comma == null or std.mem.countScalar(u8, body, ',') == 1;
                if (!digits or !one or body.len == 0 or std.mem.eql(u8, body, ",")) {
                    return "Invalid content of \\{\\}";
                }
                i = @intCast(close);
            },
            else => atom = true,
        }
    }
    assert(i >= src.len);
    return null;
}

/// The offset of the `]` that closes the bracket expression opening at `open`, or the last
/// offset when none does.
fn bracketEnd(src: Bytes, open: u32) u32 {
    assert(open < src.len);
    assert(src[open] == '[');
    var i = open + 1;
    if (i < src.len and src[i] == '^') i += 1;
    if (i < src.len and src[i] == ']') i += 1;
    while (i < src.len and src[i] != ']') : (i += 1) {
        const class = i + 1 < src.len and std.mem.findScalar(u8, ":.=", src[i + 1]) != null;
        if (src[i] == '[' and class) {
            const end = std.mem.findPos(u8, src, i + 2, &.{ src[i + 1], ']' }) orelse break;
            i = @intCast(end + 1);
        }
    }
    return @intCast(@min(i, src.len - 1));
}

fn regexMatch(sh: *Shell, subject: Bytes, f: expand.Field) Error!bool {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const a = sh.alloc();
    var src: std.ArrayList(u8) = .empty;
    for (f.bytes.items, f.flags.items) |c, flag| {
        if (flag & expand.quoted != 0 and std.mem.findScalar(
            u8,
            "\\.[]()*+?{}|^$",
            c,
        ) != null) try src.append(a, '\\');
        try src.append(a, c);
        assert(src.items.len > 0);
    }
    if (regexError(src.items)) |why| {
        sh.report("[[: invalid regular expression `{s}': {s}", .{ src.items, why });
        return error.Bad;
    }
    const re = regex.compile(a, src.items, sh.env.options.nocasematch) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Bad,
    };
    const v = try sh.env.vars.ensure("BASH_REMATCH");
    try sh.env.vars.clearArray(v);
    const groups = try regex.search(a, re, subject) orelse return false;
    for (groups, 0..) |g, k| {
        const text = if (g) |span| subject[span.start..span.end] else "";
        try sh.env.vars.setIndex(v, @intCast(k), text);
    }
    return true;
}
