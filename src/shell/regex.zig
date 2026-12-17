//! POSIX extended regular expressions for `[[ =~ ]]`, as glibc's `regcomp` reads them
//! with `REG_EXTENDED`. A shunting-yard pass turns the pattern into postfix, Thompson's
//! construction turns that into a program, and a Pike VM runs it with captures. The VM keeps
//! the longest match at the leftmost start, as POSIX requires, so no input backtracks.
const std = @import("std");
const scan = @import("scan.zig");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Error = error{ OutOfMemory, Syntax, Limit };

const Set = std.StaticBitSet(256);

/// One instruction. `x` is the next instruction, and `y` the second branch of a split.
const Inst = struct {
    op: enum { set, split, save, bol, eol, word, backref, match },
    arg: u32 = 0,
    x: u32 = dangling,
    y: u32 = dangling,
};

const dangling = std.math.maxInt(u32);

/// A compiled expression. `backrefs` marks a program that compares a captured text, which
/// runs on the backtracking matcher.
pub const Regex = struct {
    code: []const Inst,
    sets: []const Set,
    groups: u32,
    backrefs: bool = false,
    /// `^` and `$` also match beside a newline, as sed's `M` flag asks.
    multiline: bool = false,
    /// The bytes a match can start with, so the search skips other starts. Full when the
    /// expression can match empty text.
    first: Set = .full,
    /// Text that every match contains, so a subject without it cannot match.
    required: Bytes = "",
    /// Text that every match starts with, so no match starts before its first occurrence.
    prefix: Bytes = "",
    /// The sets of a program that reads one byte per set in a straight line, with no
    /// choice or assertion, so a start matches when each byte is in its set.
    linear: []const u32 = &.{},
};

pub const Span = struct { start: u32, end: u32 };

const Tok = union(enum) {
    set: u32,
    bol,
    eol,
    /// A word assertion: 0 is `\b`, 1 `\B`, 2 `\<` and 3 `\>`.
    word: u32,
    /// `\1` to `\9`, which match the text the group captured.
    backref: u32,
    empty,
    cat,
    alt,
    star,
    plus,
    quest,
    repeat: struct { min: u32, max: ?u32 },
    group: u32,
};

const max_program = 1 << 14;

fn classHit(name: Bytes, c: u8) ?bool {
    assert(name.len <= max_len);
    const eql = std.mem.eql;
    const a = std.ascii;
    if (eql(u8, name, "alpha")) return a.isAlphabetic(c);
    if (eql(u8, name, "digit")) return a.isDigit(c);
    if (eql(u8, name, "alnum")) return a.isAlphanumeric(c);
    if (eql(u8, name, "upper")) return a.isUpper(c);
    if (eql(u8, name, "lower")) return a.isLower(c);
    if (eql(u8, name, "space")) return a.isWhitespace(c);
    if (eql(u8, name, "blank")) return c == ' ' or c == '\t';
    if (eql(u8, name, "punct")) return a.isPrint(c) and !a.isAlphanumeric(c) and c != ' ';
    if (eql(u8, name, "print")) return a.isPrint(c);
    if (eql(u8, name, "graph")) return a.isPrint(c) and c != ' ';
    if (eql(u8, name, "cntrl")) return a.isControl(c);
    if (eql(u8, name, "xdigit")) return a.isHex(c);
    return null;
}

fn classSet(name: Bytes, set: *Set) bool {
    assert(name.len <= max_len);
    for (0..256) |i| {
        const hit = classHit(name, @intCast(i)) orelse return false;
        if (hit) set.set(i);
    }
    assert(set.count() <= 256);
    return true;
}

const Parser = struct {
    a: Allocator,
    src: Bytes,
    i: u32 = 0,
    fold: bool,
    /// `.` matches one UTF-8 character, as in a UTF-8 locale.
    utf8: bool = false,
    sets: std.ArrayList(Set) = .empty,
    out: std.ArrayList(Tok) = .empty,
    ops: std.ArrayList(Tok) = .empty,
    groups: u32 = 0,
    backrefs: bool = false,
    /// The previous token ends an operand, so the next operand concatenates.
    operand: bool = false,

    fn addSet(p: *Parser, set: Set) Error!Tok {
        assert(p.i <= p.src.len);
        assert(p.src.len <= max_len);
        var s = set;
        if (p.fold) for (0..256) |i| if (set.isSet(i)) {
            const c: u8 = @intCast(i);
            s.set(std.ascii.toLower(c));
            s.set(std.ascii.toUpper(c));
        };
        try p.sets.append(p.a, s);
        return .{ .set = @intCast(p.sets.items.len - 1) };
    }

    fn single(p: *Parser, c: u8) Error!Tok {
        assert(p.i <= p.src.len);
        assert(p.src.len <= max_len);
        var s: Set = .empty;
        s.set(c);
        return p.addSet(s);
    }

    fn prec(t: Tok) u8 {
        return switch (t) {
            .alt => 1,
            .cat => 2,
            else => 0,
        };
    }

    fn pushOp(p: *Parser, op: Tok) Error!void {
        assert(p.i <= p.src.len);
        assert(p.src.len <= max_len);
        while (p.ops.items.len > 0) {
            const last = p.ops.items[p.ops.items.len - 1];
            if (last == .group or prec(last) < prec(op)) break;
            try p.out.append(p.a, p.ops.pop().?);
        }
        try p.ops.append(p.a, op);
    }

    fn atom(p: *Parser, t: Tok) Error!void {
        assert(p.i <= p.src.len);
        assert(p.src.len <= max_len);
        if (p.operand) try p.pushOp(.cat);
        try p.out.append(p.a, t);
        p.operand = true;
    }

    fn bracket(p: *Parser) Error!Tok {
        assert(p.i <= p.src.len);
        assert(p.src.len <= max_len);
        const src = p.src;
        var set: Set = .empty;
        var negate = false;
        if (p.i < src.len and src[p.i] == '^') {
            negate = true;
            p.i += 1;
        }
        var first = true;
        while (p.i < src.len and (first or src[p.i] != ']')) {
            first = false;
            var c = src[p.i];
            if (c == '[' and p.i + 1 < src.len and src[p.i + 1] == ':') {
                const end = std.mem.findPos(u8, src, p.i + 2, ":]") orelse return error.Syntax;
                if (!classSet(src[p.i + 2 .. end], &set)) return error.Syntax;
                p.i = @intCast(end + 2);
                continue;
            }
            p.i += 1;
            if (c == '\\' and p.i < src.len) {
                c = src[p.i];
                p.i += 1;
            }
            if (p.i + 1 < src.len and src[p.i] == '-' and src[p.i + 1] != ']') {
                const hi = src[p.i + 1];
                p.i += 2;
                if (hi < c) return error.Syntax;
                assert(hi >= c);
                for (c..@as(u32, hi) + 1) |k| set.set(k);
                continue;
            }
            set.set(c);
        }
        if (p.i >= src.len) return error.Syntax;
        p.i += 1;
        if (negate) set.toggleAll();
        return p.addSet(set);
    }

    fn escape(p: *Parser) Error!Tok {
        assert(p.i <= p.src.len);
        assert(p.src.len <= max_len);
        if (p.i >= p.src.len) return p.single('\\');
        assert(p.i < p.src.len);
        const c = p.src[p.i];
        p.i += 1;
        var set: Set = .empty;
        switch (c) {
            'w', 'W' => {
                _ = classSet("alnum", &set);
                set.set('_');
                if (c == 'W') set.toggleAll();
                return p.addSet(set);
            },
            's', 'S' => {
                _ = classSet("space", &set);
                if (c == 'S') set.toggleAll();
                return p.addSet(set);
            },
            'b' => return .{ .word = 0 },
            'B' => return .{ .word = 1 },
            '<' => return .{ .word = 2 },
            '>' => return .{ .word = 3 },
            '1'...'9' => {
                // glibc refuses a reference to a group that has not opened.
                if (c - '0' > p.groups) return error.Syntax;
                p.backrefs = true;
                return .{ .backref = c - '0' };
            },
            else => return p.single(c),
        }
    }

    /// Appends `.` in a UTF-8 locale as one operand: an ASCII byte, or a lead byte and its
    /// continuation bytes. A byte outside a valid sequence matches nothing, as in glibc.
    fn anyChar(p: *Parser) Error!void {
        assert(p.i <= p.src.len);
        assert(p.utf8);
        if (p.operand) try p.pushOp(.cat);
        // ASCII, continuation bytes, then the lead bytes of two, three and four bytes.
        const ranges = [_][2]u8{
            .{ 0x00, 0x7f }, .{ 0x80, 0xbf }, .{ 0xc2, 0xdf }, .{ 0xe0, 0xef }, .{ 0xf0, 0xf4 },
        };
        var ids: [ranges.len]Tok = undefined;
        for (ranges, 0..) |r, k| {
            var set: Set = .empty;
            set.setRangeValue(.{ .start = r[0], .end = @as(u32, r[1]) + 1 }, true);
            try p.sets.append(p.a, set);
            ids[k] = .{ .set = @intCast(p.sets.items.len - 1) };
        }
        try p.out.append(p.a, ids[0]);
        for (1..4) |width| {
            try p.out.append(p.a, ids[width + 1]);
            for (0..width) |_| try p.out.appendSlice(p.a, &.{ ids[1], .cat });
            try p.out.append(p.a, .alt);
        }
        p.operand = true;
    }

    fn postfix(p: *Parser, t: Tok) Error!void {
        assert(p.i <= p.src.len);
        assert(p.src.len <= max_len);
        if (!p.operand) return error.Syntax;
        try p.out.append(p.a, t);
    }

    fn braces(p: *Parser) Error!?Tok {
        assert(p.i <= p.src.len);
        assert(p.src.len <= max_len);
        const src = p.src;
        const close = std.mem.findScalarPos(u8, src, p.i, '}') orelse return null;
        const body = src[p.i..close];
        assert(body.len <= src.len);
        const comma = std.mem.findScalar(u8, body, ',');
        const low = if (comma) |k| body[0..k] else body;
        // `{,n}` repeats from zero, as GNU's regex reads it.
        const lo = if (comma != null and low.len == 0 and body.len > 1)
            0
        else
            std.fmt.parseInt(u32, low, 10) catch return null;
        var hi: ?u32 = lo;
        if (comma) |k| hi = if (k + 1 == body.len) null else std.fmt.parseInt(
            u32,
            body[k + 1 ..],
            10,
        ) catch return null;
        if (hi != null and hi.? < lo) return error.Syntax;
        if (lo > 255 or (hi orelse 0) > 255) return error.Limit;
        p.i = @intCast(close + 1);
        return .{ .repeat = .{ .min = lo, .max = hi } };
    }

    fn parse(p: *Parser) Error!void {
        assert(p.i <= p.src.len);
        assert(p.src.len <= max_len);
        while (p.i < p.src.len) {
            const c = p.src[p.i];
            p.i += 1;
            switch (c) {
                '(' => {
                    if (p.operand) try p.pushOp(.cat);
                    p.groups += 1;
                    try p.ops.append(p.a, .{ .group = p.groups });
                    assert(p.ops.items.len > 0);
                    p.operand = false;
                },
                ')' => try p.closeGroup(),
                '|' => {
                    if (!p.operand) try p.out.append(p.a, .empty);
                    try p.pushOp(.alt);
                    p.operand = false;
                },
                '*' => try p.postfix(.star),
                '+' => try p.postfix(.plus),
                '?' => try p.postfix(.quest),
                '{' => if (try p.braces()) |t| try p.postfix(t) else try p.atom(try p.single('{')),
                '^' => try p.atom(.bol),
                '$' => try p.atom(.eol),
                // POSIX `.` without REG_NEWLINE matches a newline too.
                '.' => if (p.utf8) try p.anyChar() else try p.atom(try p.addSet(.full)),
                '[' => try p.atom(try p.bracket()),
                '\\' => try p.atom(try p.escape()),
                else => try p.atom(try p.single(c)),
            }
        }
        if (!p.operand) try p.out.append(p.a, .empty);
        while (p.ops.pop()) |op| {
            if (op == .group) return error.Syntax;
            try p.out.append(p.a, op);
        }
    }

    fn closeGroup(p: *Parser) Error!void {
        assert(p.i <= p.src.len);
        assert(p.src.len <= max_len);
        if (!p.operand) try p.out.append(p.a, .empty);
        while (p.ops.pop()) |op| {
            if (op == .group) {
                try p.out.append(p.a, op);
                assert(p.out.items.len > 0);
                p.operand = true;
                return;
            }
            try p.out.append(p.a, op);
        }
        return error.Syntax;
    }
};

const Patch = struct { pc: u32, y: bool };

const Frag = struct { lo: u32, hi: u32, start: u32, outs: std.ArrayList(Patch) };

const Gen = struct {
    a: Allocator,
    code: std.ArrayList(Inst) = .empty,

    fn emit(g: *Gen, inst: Inst) Error!u32 {
        assert(g.code.items.len <= max_program);
        assert(g.code.items.len <= max_len);
        if (g.code.items.len >= max_program) return error.Limit;
        try g.code.append(g.a, inst);
        return @intCast(g.code.items.len - 1);
    }

    fn patch(g: *Gen, outs: []const Patch, target: u32) void {
        assert(g.code.items.len <= max_program);
        assert(outs.len <= max_len);
        for (outs) |o| {
            if (o.y) g.code.items[o.pc].y = target else g.code.items[o.pc].x = target;
        }
    }

    fn single(g: *Gen, inst: Inst, lo: u32) Error!Frag {
        assert(g.code.items.len <= max_program);
        assert(g.code.items.len <= max_len);
        const pc = try g.emit(inst);
        var outs: std.ArrayList(Patch) = .empty;
        try outs.append(g.a, .{ .pc = pc, .y = false });
        return .{ .lo = lo, .hi = pc + 1, .start = pc, .outs = outs };
    }

    fn copy(g: *Gen, f: Frag) Error!Frag {
        assert(g.code.items.len <= max_program);
        assert(g.code.items.len <= max_len);
        const base: u32 = @intCast(g.code.items.len);
        const delta = base - f.lo;
        for (f.lo..f.hi) |pc| {
            var inst = g.code.items[pc];
            if (inst.x != dangling) inst.x += delta;
            if (inst.y != dangling) inst.y += delta;
            _ = try g.emit(inst);
        }
        var outs: std.ArrayList(Patch) = .empty;
        for (f.outs.items) |o| try outs.append(g.a, .{ .pc = o.pc + delta, .y = o.y });
        return .{
            .lo = base,
            .hi = @intCast(g.code.items.len),
            .start = f.start + delta,
            .outs = outs,
        };
    }

    fn cat(g: *Gen, f1: Frag, f2: Frag) Frag {
        assert(g.code.items.len <= max_program);
        assert(g.code.items.len <= max_len);
        g.patch(f1.outs.items, f2.start);
        return .{ .lo = f1.lo, .hi = f2.hi, .start = f1.start, .outs = f2.outs };
    }

    fn quest(g: *Gen, f: Frag) Error!Frag {
        assert(g.code.items.len <= max_program);
        assert(g.code.items.len <= max_len);
        const pc = try g.emit(.{ .op = .split, .x = f.start });
        var outs = f.outs;
        try outs.append(g.a, .{ .pc = pc, .y = true });
        return .{ .lo = f.lo, .hi = pc + 1, .start = pc, .outs = outs };
    }

    fn star(g: *Gen, f: Frag, plus: bool) Error!Frag {
        assert(g.code.items.len <= max_program);
        assert(g.code.items.len <= max_len);
        const pc = try g.emit(.{ .op = .split, .x = f.start });
        g.patch(f.outs.items, pc);
        var outs: std.ArrayList(Patch) = .empty;
        try outs.append(g.a, .{ .pc = pc, .y = true });
        return .{ .lo = f.lo, .hi = pc + 1, .start = if (plus) f.start else pc, .outs = outs };
    }

    fn repeat(g: *Gen, f: Frag, min: u32, max: ?u32) Error!Frag {
        assert(g.code.items.len <= max_program);
        assert(g.code.items.len <= max_len);
        const total = if (max) |m| m else min + 1;
        if (total == 0) return emptyFrag(g);
        assert(total != 0);
        var copies: std.ArrayList(Frag) = .empty;
        try copies.append(g.a, f);
        for (1..total) |_| try copies.append(g.a, try g.copy(f));
        var k: u32 = 0;
        var result: ?Frag = null;
        while (k < total) : (k += 1) {
            var c = copies.items[k];
            if (k >= min) c = if (max == null) try g.star(c, false) else try g.quest(c);
            result = if (result) |r| g.cat(r, c) else c;
        }
        var r = result.?;
        r.lo = f.lo;
        r.hi = @intCast(g.code.items.len);
        return r;
    }
};

fn emptyFrag(g: *Gen) Error!Frag {
    assert(g.code.items.len <= max_program);
    assert(g.code.items.len <= max_len);
    const pc = try g.emit(.{ .op = .split });
    g.code.items[pc].y = dangling;
    var outs: std.ArrayList(Patch) = .empty;
    try outs.append(g.a, .{ .pc = pc, .y = false });
    try outs.append(g.a, .{ .pc = pc, .y = true });
    return .{ .lo = pc, .hi = pc + 1, .start = pc, .outs = outs };
}

fn generate(g: *Gen, toks: []const Tok) Error!Frag {
    assert(g.code.items.len <= max_program);
    assert(toks.len <= max_len);
    var stack: std.ArrayList(Frag) = .empty;
    for (toks) |t| {
        const lo: u32 = @intCast(g.code.items.len);
        switch (t) {
            .set => |s| try stack.append(g.a, try g.single(.{ .op = .set, .arg = s }, lo)),
            .bol => try stack.append(g.a, try g.single(.{ .op = .bol }, lo)),
            .eol => try stack.append(g.a, try g.single(.{ .op = .eol }, lo)),
            .word => |k| try stack.append(g.a, try g.single(.{ .op = .word, .arg = k }, lo)),
            .backref => |n| try stack.append(
                g.a,
                try g.single(.{ .op = .backref, .arg = n }, lo),
            ),
            .empty => try stack.append(g.a, try emptyFrag(g)),
            .cat, .alt => {
                const f2 = stack.pop() orelse return error.Syntax;
                const f1 = stack.pop() orelse return error.Syntax;
                if (t == .cat) {
                    try stack.append(g.a, g.cat(f1, f2));
                    assert(stack.items.len > 0);
                    continue;
                }
                const pc = try g.emit(.{ .op = .split, .x = f1.start, .y = f2.start });
                var outs = f1.outs;
                try outs.appendSlice(g.a, f2.outs.items);
                try stack.append(g.a, .{ .lo = f1.lo, .hi = pc + 1, .start = pc, .outs = outs });
            },
            .star, .plus, .quest, .repeat => {
                const f = stack.pop() orelse return error.Syntax;
                try stack.append(g.a, switch (t) {
                    .star => try g.star(f, false),
                    .plus => try g.star(f, true),
                    .quest => try g.quest(f),
                    .repeat => |r| try g.repeat(f, r.min, r.max),
                    else => unreachable,
                });
            },
            .group => |n| {
                const f = stack.pop() orelse return error.Syntax;
                const open = try g.emit(.{ .op = .save, .arg = n * 2, .x = f.start });
                const close = try g.emit(.{ .op = .save, .arg = n * 2 + 1 });
                g.patch(f.outs.items, close);
                var outs: std.ArrayList(Patch) = .empty;
                try outs.append(g.a, .{ .pc = close, .y = false });
                try stack.append(
                    g.a,
                    .{ .lo = f.lo, .hi = close + 1, .start = open, .outs = outs },
                );
            },
        }
    }
    if (stack.items.len != 1) return error.Syntax;
    return stack.items[0];
}

/// Compiles an extended regular expression. `fold` ignores case.
pub fn compile(a: Allocator, src: Bytes, fold: bool) Error!Regex {
    assert(src.len <= max_len);
    return compileWith(a, src, .{ .fold = fold });
}

/// How `compileWith` reads an expression.
pub const Options = struct { fold: bool = false, utf8: bool = false };

/// Compiles an extended regular expression with a choice of case folding and locale.
pub fn compileWith(a: Allocator, src: Bytes, options: Options) Error!Regex {
    assert(src.len <= max_len);
    var p: Parser = .{ .a = a, .src = src, .fold = options.fold, .utf8 = options.utf8 };
    try p.parse();
    try p.out.append(a, .{ .group = 0 });
    assert(p.out.items.len > 0);
    var g: Gen = .{ .a = a };
    const f = try generate(&g, p.out.items);
    const done = try g.emit(.{ .op = .match });
    g.patch(f.outs.items, done);
    const entry = try g.emit(.{ .op = .split, .x = f.start, .y = f.start });
    assert(entry + 1 == g.code.items.len);
    var re: Regex = .{
        .code = g.code.items,
        .sets = p.sets.items,
        .groups = p.groups,
        .backrefs = p.backrefs,
    };
    re.first = try firstBytes(a, re);
    re.linear = try linearSets(a, re);
    if (try fixedText(a, p.out.items, p.sets.items)) |fixed| {
        re.required = fixed.req;
        re.prefix = fixed.pre;
    }
    return re;
}

/// The most groups a straight-line program takes, so its captures fit a fixed array.
const max_linear_groups = 15;

/// The sets the program reads from its start to its match, when it reads them in a straight
/// line through captures only. Empty when it branches, asserts or matches empty text.
fn linearSets(a: Allocator, re: Regex) Error![]const u32 {
    assert(re.code.len > 0);
    if (re.groups > max_linear_groups) return &.{};
    var out: std.ArrayList(u32) = .empty;
    var pc: u32 = @intCast(re.code.len - 1);
    for (0..re.code.len) |_| {
        if (pc == dangling) break;
        const inst = re.code[pc];
        switch (inst.op) {
            .save => pc = inst.x,
            .set => {
                try out.append(a, inst.arg);
                pc = inst.x;
            },
            .match => return out.toOwnedSlice(a),
            // A split to one place is a jump, as the program's entry is.
            .split => if (inst.x == inst.y) {
                pc = inst.x;
            } else break,
            .bol, .eol, .word, .backref => break,
        }
    }
    out.deinit(a);
    return &.{};
}

/// What `fixedText` knows about a fragment: the whole text it matches when that is fixed,
/// the fixed text it starts and ends with, and the longest text it always contains.
const Fixed = struct { exact: ?Bytes, pre: Bytes, suf: Bytes, req: Bytes };

fn longest(a: Bytes, b: Bytes) Bytes {
    return if (b.len > a.len) b else a;
}

/// The fixed texts of the whole postfix program, or null when its shape is unknown.
/// Alternation and optional parts contribute nothing, which only weakens the filters.
fn fixedText(a: Allocator, toks: []const Tok, sets: []const Set) Error!?Fixed {
    assert(toks.len <= max_program);
    var stack: std.ArrayList(Fixed) = .empty;
    defer stack.deinit(a);
    const none: Fixed = .{ .exact = null, .pre = "", .suf = "", .req = "" };
    for (toks) |t| {
        const f: Fixed = switch (t) {
            .set => |k| blk: {
                if (sets[k].count() != 1) break :blk none;
                const c = try a.dupe(u8, &.{@intCast(sets[k].findFirstSet().?)});
                break :blk .{ .exact = c, .pre = c, .suf = c, .req = c };
            },
            .empty => .{ .exact = "", .pre = "", .suf = "", .req = "" },
            .bol, .eol, .word, .backref => none,
            .cat => blk: {
                const y = stack.pop() orelse return null;
                const x = stack.pop() orelse return null;
                if (x.exact != null and y.exact != null) {
                    const e = try std.mem.concat(a, u8, &.{ x.exact.?, y.exact.? });
                    break :blk .{ .exact = e, .pre = e, .suf = e, .req = e };
                }
                const pre = if (x.exact) |e| try std.mem.concat(a, u8, &.{ e, y.pre }) else x.pre;
                const suf = if (y.exact) |e| try std.mem.concat(a, u8, &.{ x.suf, e }) else y.suf;
                const join = try std.mem.concat(a, u8, &.{ x.suf, y.pre });
                break :blk .{
                    .exact = null,
                    .pre = pre,
                    .suf = suf,
                    .req = longest(longest(x.req, y.req), longest(join, longest(pre, suf))),
                };
            },
            .alt => blk: {
                _ = stack.pop() orelse return null;
                _ = stack.pop() orelse return null;
                break :blk none;
            },
            .star, .quest => blk: {
                _ = stack.pop() orelse return null;
                break :blk none;
            },
            .plus => blk: {
                const x = stack.pop() orelse return null;
                break :blk .{ .exact = null, .pre = x.pre, .suf = x.suf, .req = x.req };
            },
            .repeat => |r| blk: {
                const x = stack.pop() orelse return null;
                if (r.min == 0) break :blk none;
                break :blk .{ .exact = null, .pre = x.pre, .suf = x.suf, .req = x.req };
            },
            .group => stack.pop() orelse return null,
        };
        try stack.append(a, f);
    }
    if (stack.items.len != 1) return null;
    return stack.items[0];
}

/// The union of the sets the program can read first, or every byte when it can reach a
/// match or a back-reference without reading. Assertions count as passing.
fn firstBytes(a: Allocator, re: Regex) Error!Set {
    assert(re.code.len > 0);
    var out: Set = .empty;
    const seen = try a.alloc(bool, re.code.len);
    defer a.free(seen);
    @memset(seen, false);
    var stack: std.ArrayList(u32) = .empty;
    defer stack.deinit(a);
    try stack.append(a, @intCast(re.code.len - 1));
    for (0..re.code.len * 2 + 2) |_| {
        const pc = stack.pop() orelse return out;
        if (pc == dangling or seen[pc]) continue;
        seen[pc] = true;
        const inst = re.code[pc];
        switch (inst.op) {
            .split => {
                try stack.append(a, inst.y);
                try stack.append(a, inst.x);
            },
            .save, .bol, .eol, .word => try stack.append(a, inst.x),
            .set => out.setUnion(re.sets[inst.arg]),
            .match, .backref => return .full,
        }
    }
    return .full;
}

/// The threads of one step of the Pike VM: their instructions in priority order, each with
/// its captures in `caps`, `ncap` at a time.
const List = struct {
    pcs: []u32,
    caps: []i32,
    len: u32 = 0,
};

/// A Pike VM that runs every start in one pass over the text. Threads stay in order of
/// their start, so the leftmost match wins, and one start's threads keep the longest end.
/// It takes all its memory at `init`, so a search allocates nothing per byte or start.
const Vm = struct {
    re: Regex,
    s: Bytes,
    ncap: u32,
    marks: []u32,
    gen: u32 = 0,
    clist: List,
    nlist: List,
    /// The pending instructions of a closure, with an index into `slots` for their
    /// captures.
    stack: []Pending,
    slots: []i32,
    best: []i32,
    found: bool = false,
    /// The first match ends the run, for a caller that only asks whether one exists.
    exists: bool = false,
    /// The expression can start with any byte, so no start is skipped.
    any: bool,

    const Pending = struct { pc: u32, slot: u32 };

    /// The memory `init` takes for `re`, in `i32`s, so one allocation holds it.
    fn words(re: Regex, ncap: u32) usize {
        const n = re.code.len;
        return n + 2 * (n + n * ncap) + (2 * n + 2) * 2 + (n + 1) * ncap + ncap;
    }

    fn init(re: Regex, s: Bytes, ncap: u32, mem: []i32) Vm {
        assert(mem.len == words(re, ncap));
        const n = re.code.len;
        var rest = mem;
        const take = struct {
            fn f(r: *[]i32, len: usize) []i32 {
                const out = r.*[0..len];
                r.* = r.*[len..];
                return out;
            }
        }.f;
        const marks: []u32 = @ptrCast(take(&rest, n));
        @memset(marks, 0);
        const cl: List = .{ .pcs = @ptrCast(take(&rest, n)), .caps = take(&rest, n * ncap) };
        const nl: List = .{ .pcs = @ptrCast(take(&rest, n)), .caps = take(&rest, n * ncap) };
        const stack: []Pending = @ptrCast(take(&rest, (2 * n + 2) * 2));
        const slots = take(&rest, (n + 1) * ncap);
        const best = take(&rest, ncap);
        assert(rest.len == 0);
        return .{
            .re = re,
            .s = s,
            .ncap = ncap,
            .marks = marks,
            .clist = cl,
            .nlist = nl,
            .stack = stack,
            .slots = slots,
            .best = best,
            .any = re.first.count() == 256,
        };
    }

    /// Adds `pc0` and every instruction it reaches without input to `list`, in priority
    /// order, each with its own copy of the captures.
    fn add(vm: *Vm, list: *List, pc0: u32, caps0: []const i32, pos: u32) Error!void {
        assert(caps0.len == vm.ncap);
        assert(list.len <= vm.re.code.len);
        const ncap = vm.ncap;
        // A seed's captures already sit in the first slot.
        if (caps0.ptr != vm.slots.ptr) @memcpy(vm.slots[0..ncap], caps0);
        var used: u32 = 1;
        var top: u32 = 0;
        vm.stack[0] = .{ .pc = pc0, .slot = 0 };
        top = 1;
        for (0..vm.re.code.len * 4 + 4) |_| {
            if (top == 0) return;
            top -= 1;
            const t = vm.stack[top];
            if (t.pc == dangling or vm.marks[t.pc] == vm.gen) continue;
            vm.marks[t.pc] = vm.gen;
            const inst = vm.re.code[t.pc];
            var next: ?Pending = null;
            switch (inst.op) {
                .split => {
                    vm.stack[top] = .{ .pc = inst.y, .slot = t.slot };
                    top += 1;
                    next = .{ .pc = inst.x, .slot = t.slot };
                },
                .save => {
                    const from = vm.slots[t.slot * ncap ..][0..ncap];
                    const into = vm.slots[used * ncap ..][0..ncap];
                    @memcpy(into, from);
                    if (inst.arg < ncap) into[inst.arg] = @intCast(pos);
                    next = .{ .pc = inst.x, .slot = used };
                    used += 1;
                },
                .bol => if (lineStart(vm.re, vm.s, pos)) {
                    next = .{ .pc = inst.x, .slot = t.slot };
                },
                .eol => if (lineEnd(vm.re, vm.s, pos)) {
                    next = .{ .pc = inst.x, .slot = t.slot };
                },
                .word => if (wordHolds(vm.s, pos, inst.arg)) {
                    next = .{ .pc = inst.x, .slot = t.slot };
                },
                .set, .match, .backref => {
                    const k = list.len;
                    list.pcs[k] = t.pc;
                    @memcpy(list.caps[k * ncap ..][0..ncap], vm.slots[t.slot * ncap ..][0..ncap]);
                    list.len += 1;
                },
            }
            if (next) |n| {
                vm.stack[top] = n;
                top += 1;
            }
        }
        return error.Limit;
    }

    /// Adds a thread that starts at `pos`, behind every thread that started earlier.
    fn seed(vm: *Vm, list: *List, pos: u32) Error!void {
        assert(pos <= vm.s.len);
        const fresh = vm.slots[0..vm.ncap];
        @memset(fresh, -1);
        return vm.add(list, @intCast(vm.re.code.len - 1), fresh, pos);
    }

    /// Runs from `from` and leaves the leftmost-longest match in `best` when `found`.
    fn run(vm: *Vm, from: u32) Error!void {
        assert(from <= vm.s.len);
        assert(vm.ncap >= 2);
        const s = vm.s;
        var pos = from;
        vm.gen += 1;
        vm.clist.len = 0;
        if (vm.any or (pos < s.len and vm.re.first.isSet(s[pos]))) try vm.seed(&vm.clist, pos);
        while (true) {
            vm.gen += 1;
            vm.nlist.len = 0;
            var k: u32 = 0;
            while (k < vm.clist.len) : (k += 1) {
                const caps = vm.clist.caps[k * vm.ncap ..][0..vm.ncap];
                if (vm.found and caps[0] > vm.best[0]) break;
                const inst = vm.re.code[vm.clist.pcs[k]];
                if (inst.op == .match) {
                    const better = !vm.found or caps[0] < vm.best[0] or
                        (caps[0] == vm.best[0] and caps[1] > vm.best[1]);
                    if (better) @memcpy(vm.best, caps);
                    vm.found = true;
                    if (vm.exists) return;
                    continue;
                }
                if (pos < s.len and vm.re.sets[inst.arg].isSet(s[pos])) {
                    try vm.add(&vm.nlist, inst.x, caps, pos + 1);
                }
            }
            if (pos >= s.len) return;
            pos += 1;
            if (!vm.found) {
                // With no thread alive, the next start that can match is the next byte in
                // the first set.
                if (vm.nlist.len == 0 and !vm.any) {
                    while (pos < s.len and !vm.re.first.isSet(s[pos])) pos += 1;
                    if (pos >= s.len) {
                        // Only an empty match could start at the end, and the first set
                        // rules that out.
                        return;
                    }
                }
                try vm.seed(&vm.nlist, pos);
            }
            if (vm.nlist.len == 0 and vm.found) return;
            const swap = vm.clist;
            vm.clist = vm.nlist;
            vm.nlist = swap;
        }
    }
};

fn wordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// Whether a word assertion holds between `s[pos - 1]` and `s[pos]`.
fn wordHolds(s: Bytes, pos: u32, kind: u32) bool {
    assert(s.len <= max_len);
    assert(pos <= s.len);
    const before = pos > 0 and wordChar(s[pos - 1]);
    const after = pos < s.len and wordChar(s[pos]);
    return switch (kind) {
        0 => before != after,
        1 => before == after,
        2 => !before and after,
        else => before and !after,
    };
}

/// Whether `^` matches at `pos`: at the start, or after a newline in multiline mode.
fn lineStart(re: Regex, s: Bytes, pos: u32) bool {
    assert(s.len <= max_len);
    assert(pos <= s.len);
    return pos == 0 or (re.multiline and s[pos - 1] == '\n');
}

/// Whether `$` matches at `pos`: at the end, or before a newline in multiline mode.
fn lineEnd(re: Regex, s: Bytes, pos: u32) bool {
    assert(s.len <= max_len);
    assert(pos <= s.len);
    return pos == s.len or (re.multiline and s[pos] == '\n');
}

const Frame = struct { pc: u32, pos: u32, caps: []i32 };

/// The most paths the backtracking matcher walks at one start before it gives up.
const max_steps = 1 << 20;

/// Matches a program with back-references at `start` by walking every path, since a Pike
/// VM cannot compare a captured text. Keeps the longest match, as POSIX requires.
fn backtrack(a: Allocator, re: Regex, s: Bytes, start: u32) Error!?[]i32 {
    assert(s.len <= max_len);
    assert(start <= s.len);
    const caps0 = try a.alloc(i32, (re.groups + 1) * 2);
    @memset(caps0, -1);
    var stack: std.ArrayList(Frame) = .empty;
    try stack.append(a, .{ .pc = @intCast(re.code.len - 1), .pos = start, .caps = caps0 });
    var best: ?[]i32 = null;
    for (0..max_steps) |_| {
        const f = stack.pop() orelse return best;
        if (f.pc == dangling) continue;
        const inst = re.code[f.pc];
        const next: Frame = .{ .pc = inst.x, .pos = f.pos, .caps = f.caps };
        switch (inst.op) {
            .split => {
                try stack.append(a, .{ .pc = inst.y, .pos = f.pos, .caps = f.caps });
                try stack.append(a, next);
            },
            .save => {
                const caps = try a.dupe(i32, f.caps);
                if (inst.arg < caps.len) caps[inst.arg] = @intCast(f.pos);
                try stack.append(a, .{ .pc = inst.x, .pos = f.pos, .caps = caps });
            },
            .bol => if (lineStart(re, s, f.pos)) try stack.append(a, next),
            .eol => if (lineEnd(re, s, f.pos)) try stack.append(a, next),
            .word => if (wordHolds(s, f.pos, inst.arg)) try stack.append(a, next),
            .set => if (f.pos < s.len and re.sets[inst.arg].isSet(s[f.pos])) {
                try stack.append(a, .{ .pc = inst.x, .pos = f.pos + 1, .caps = f.caps });
            },
            .backref => if (captured(s, f.caps, inst.arg)) |text| {
                if (std.mem.startsWith(u8, s[f.pos..], text)) try stack.append(
                    a,
                    .{ .pc = inst.x, .pos = f.pos + @as(u32, @intCast(text.len)), .caps = f.caps },
                );
            },
            .match => if (best == null or f.caps[1] > best.?[1]) {
                best = f.caps;
            },
        }
    }
    return error.Limit;
}

/// The text group `n` captured, or null while it is unset, where a reference fails.
fn captured(s: Bytes, caps: []const i32, n: u32) ?Bytes {
    assert(s.len <= max_len);
    assert(n * 2 + 1 < caps.len);
    const lo = caps[n * 2];
    const hi = caps[n * 2 + 1];
    if (lo < 0 or hi < lo) return null;
    return s[@intCast(lo)..@intCast(hi)];
}

/// Rewrites a POSIX basic regular expression in the extended syntax `compile` reads, as
/// GNU grep's `-G` reads it: `\(`, `\{`, `\|`, `\+` and `\?` are operators, the bare
/// characters are literals, and `*` at the start of an expression is a literal.
pub fn fromBasic(a: Allocator, src: Bytes) Error!Bytes {
    assert(src.len <= max_len);
    var out: std.ArrayList(u8) = .empty;
    var i: u32 = 0;
    var start = true;
    while (i < src.len) : (i += 1) {
        const c = src[i];
        if (c == '[') {
            const end = bracketEnd(src, i);
            try out.appendSlice(a, src[i..end]);
            i = end - 1;
            start = false;
            continue;
        }
        if (c == '\\' and i + 1 < src.len) {
            const n = src[i + 1];
            i += 1;
            switch (n) {
                '(', ')', '{', '}', '|', '+', '?' => try out.append(a, n),
                else => try out.appendSlice(a, &.{ '\\', n }),
            }
            start = n == '(' or n == '|';
            continue;
        }
        const literal = switch (c) {
            '(', ')', '{', '}', '|', '+', '?' => true,
            '*' => start,
            '^' => !start,
            '$' => i + 1 < src.len and !(src[i + 1] == '\\' and i + 2 < src.len and
                (src[i + 2] == ')' or src[i + 2] == '|')),
            else => false,
        };
        if (literal) try out.append(a, '\\');
        try out.append(a, c);
        assert(out.items.len > 0);
        start = c == '^' and !literal;
    }
    assert(out.items.len <= src.len * 2);
    return out.items;
}

fn bracketEnd(src: Bytes, open: u32) u32 {
    assert(src.len <= max_len);
    var i = open + 1;
    if (i < src.len and src[i] == '^') i += 1;
    if (i < src.len and src[i] == ']') i += 1;
    while (i < src.len) : (i += 1) {
        if (src[i] == '[' and i + 1 < src.len and (src[i + 1] == ':' or src[i + 1] == '.' or
            src[i + 1] == '='))
        {
            const close = std.mem.indexOfPos(u8, src, i + 2, &.{ src[i + 1], ']' }) orelse
                return @intCast(src.len);
            i = @intCast(close + 1);
            continue;
        }
        if (src[i] == ']') return i + 1;
    }
    return @intCast(src.len);
}

/// Finds the leftmost-longest match. Returns each group's span, null for an unset group.
pub fn search(a: Allocator, re: Regex, s: Bytes) Error!?[]const ?Span {
    assert(s.len <= max_len);
    return searchAt(a, re, s, 0);
}

/// Finds the leftmost-longest match that starts at or after `from`, with `^` and word
/// assertions still reading the whole string. Returns each group's span in memory from `a`.
pub fn searchAt(a: Allocator, re: Regex, s: Bytes, from: u32) Error!?[]const ?Span {
    assert(s.len <= max_len);
    assert(from <= s.len);
    const out = try a.alloc(?Span, re.groups + 1);
    if (try searchInto(a, re, s, from, out)) return out;
    a.free(out);
    return null;
}

/// Finds the leftmost-longest match as `searchAt` does and writes each group's span into
/// `out`, which holds one per group and the whole match. Returns whether a match exists.
/// The search frees its scratch memory before it returns, so a caller that loops over lines
/// with one arena and one `out` keeps nothing per line.
pub fn searchInto(a: Allocator, re: Regex, s: Bytes, from: u32, out: []?Span) Error!bool {
    assert(s.len <= max_len);
    assert(from <= s.len);
    assert(out.len == re.groups + 1);
    const ncap = (re.groups + 1) * 2;
    if (re.linear.len > 0) {
        const start = linearStart(re, s, from) orelse return false;
        linearCaps(re, start, out);
        return true;
    }
    if (re.required.len > 0 and scan.find(s, from, re.required) == null) return false;
    if (re.backrefs) {
        var start: u32 = @intCast(from);
        while (start <= s.len) : (start += 1) {
            if (try backtrack(a, re, s, start)) |caps| {
                _ = fill(out, caps);
                return true;
            }
        }
        return false;
    }
    // Raw memory: the VM writes each word before it reads it, so no fill is needed.
    const len = Vm.words(re, ncap);
    const raw = a.rawAlloc(len * 4, .of(i32), @returnAddress()) orelse return error.OutOfMemory;
    const mem: []i32 = @as([*]i32, @ptrCast(@alignCast(raw)))[0..len];
    defer a.rawFree(@ptrCast(mem), .of(i32), @returnAddress());
    var vm: Vm = .init(re, s, ncap, mem);
    try vm.run(from);
    if (!vm.found) return false;
    _ = fill(out, vm.best);
    return true;
}

/// Whether `re` matches in `s` at or after `from`, as `searchAt` finds. Tracks only the
/// whole match and stops at the first one, so a line filter pays no captures.
pub fn matches(a: Allocator, re: Regex, s: Bytes, from: u32) Error!bool {
    assert(s.len <= max_len);
    assert(from <= s.len);
    if (re.backrefs) return (try searchAt(a, re, s, from)) != null;
    if (re.linear.len > 0) return linearMatch(re, s, from);
    if (re.required.len > 0 and scan.find(s, from, re.required) == null) return false;
    const len = Vm.words(re, 2);
    const raw = a.rawAlloc(len * 4, .of(i32), @returnAddress()) orelse return error.OutOfMemory;
    const mem: []i32 = @as([*]i32, @ptrCast(@alignCast(raw)))[0..len];
    defer a.rawFree(@ptrCast(mem), .of(i32), @returnAddress());
    var vm: Vm = .init(re, s, 2, mem);
    vm.exists = true;
    try vm.run(from);
    return vm.found;
}

/// Whether a straight-line program matches at some start at or after `from`. Starts come
/// from a vector search for the prefix when the program has one.
fn linearMatch(re: Regex, s: Bytes, from: u32) bool {
    return linearStart(re, s, from) != null;
}

/// The leftmost start at or after `from` where a straight-line program matches. Its
/// matches all have one length, so the leftmost is also the longest.
fn linearStart(re: Regex, s: Bytes, from: u32) ?u32 {
    assert(re.linear.len > 0);
    assert(from <= s.len);
    const n: u32 = @intCast(re.linear.len);
    if (s.len < n) return null;
    const last: u32 = @intCast(s.len - n);
    var start = from;
    while (start <= last) : (start += 1) {
        if (re.prefix.len > 0) start = scan.find(s, start, re.prefix) orelse return null;
        if (start > last) return null;
        const hit = for (re.linear, 0..) |k, i| {
            if (!re.sets[k].isSet(s[start + i])) break false;
        } else true;
        if (hit) return start;
    }
    return null;
}

/// Writes the groups of a straight-line match at `start` into `out`: each save records how
/// many sets the program read before it.
fn linearCaps(re: Regex, start: u32, out: []?Span) void {
    assert(re.linear.len > 0);
    assert(out.len == re.groups + 1);
    var caps: [2 * (max_linear_groups + 1)]i32 = @splat(-1);
    const ncap = @min(caps.len, out.len * 2);
    var read: u32 = 0;
    var pc: u32 = @intCast(re.code.len - 1);
    for (0..re.code.len) |_| {
        const inst = re.code[pc];
        switch (inst.op) {
            .save => {
                if (inst.arg < ncap) caps[inst.arg] = @intCast(start + read);
                pc = inst.x;
            },
            .set => {
                read += 1;
                pc = inst.x;
            },
            .split => pc = inst.x,
            else => break,
        }
    }
    _ = fill(out, caps[0 .. out.len * 2]);
}

/// Writes each group's span from a match's captures into `out`.
fn fill(out: []?Span, caps: []const i32) []const ?Span {
    assert(caps.len == out.len * 2);
    for (out, 0..) |*o, k| {
        const lo = caps[k * 2];
        const hi = caps[k * 2 + 1];
        o.* = if (lo < 0 or hi < 0) null else .{
            .start = @intCast(lo),
            .end = @intCast(hi),
        };
    }
    return out;
}
