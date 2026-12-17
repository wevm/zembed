//! POSIX extended regular expressions for `[[ =~ ]]`, as glibc's `regcomp` reads them
//! with `REG_EXTENDED`. A shunting-yard pass turns the pattern into postfix, Thompson's
//! construction turns that into a program, and a Pike VM runs it with captures. The VM keeps
//! the longest match at the leftmost start, as POSIX requires, so no input backtracks.
const std = @import("std");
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
    return .{
        .code = g.code.items,
        .sets = p.sets.items,
        .groups = p.groups,
        .backrefs = p.backrefs,
    };
}

const Thread = struct { pc: u32, caps: []i32 };

const Vm = struct {
    a: Allocator,
    re: Regex,
    s: Bytes,
    marks: []u32,
    gen: u32 = 0,
    ncap: u32,
    best: ?[]i32 = null,
    best_end: i32 = -1,

    /// Adds `pc` and every instruction it reaches without input, in priority order.
    fn add(vm: *Vm, list: *std.ArrayList(Thread), pc0: u32, caps0: []i32, pos: u32) Error!void {
        assert(caps0.len <= max_len);
        var stack: std.ArrayList(Thread) = .empty;
        try stack.append(vm.a, .{ .pc = pc0, .caps = caps0 });
        assert(stack.items.len > 0);
        for (0..vm.re.code.len * 4 + 4) |_| {
            const t = stack.pop() orelse return;
            if (t.pc == dangling or vm.marks[t.pc] == vm.gen) continue;
            vm.marks[t.pc] = vm.gen;
            const inst = vm.re.code[t.pc];
            switch (inst.op) {
                .split => {
                    try stack.append(vm.a, .{ .pc = inst.y, .caps = t.caps });
                    try stack.append(vm.a, .{ .pc = inst.x, .caps = t.caps });
                },
                .save => {
                    const caps = try vm.a.dupe(i32, t.caps);
                    if (inst.arg < caps.len) caps[inst.arg] = @intCast(pos);
                    try stack.append(vm.a, .{ .pc = inst.x, .caps = caps });
                },
                .bol => if (lineStart(vm.re, vm.s, pos)) try stack.append(
                    vm.a,
                    .{ .pc = inst.x, .caps = t.caps },
                ),
                .eol => if (lineEnd(vm.re, vm.s, pos)) try stack.append(
                    vm.a,
                    .{ .pc = inst.x, .caps = t.caps },
                ),
                .word => if (vm.atWord(pos, inst.arg)) try stack.append(
                    vm.a,
                    .{ .pc = inst.x, .caps = t.caps },
                ),
                .set, .match, .backref => try list.append(vm.a, t),
            }
        }
        return error.Limit;
    }

    fn wordChar(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_';
    }

    fn atWord(vm: *Vm, pos: u32, kind: u32) bool {
        assert(vm.s.len <= max_len);
        assert(pos <= vm.s.len);
        return wordHolds(vm.s, pos, kind);
    }

    fn run(vm: *Vm, start: u32) Error!void {
        assert(vm.s.len <= max_len);
        assert(vm.marks.len <= max_len);
        var clist: std.ArrayList(Thread) = .empty;
        const caps = try vm.a.alloc(i32, vm.ncap);
        assert(caps.len == vm.ncap);
        @memset(caps, -1);
        vm.gen += 1;
        try vm.add(&clist, @intCast(vm.re.code.len - 1), caps, start);
        var pos = start;
        while (clist.items.len > 0) : (pos += 1) {
            var nlist: std.ArrayList(Thread) = .empty;
            vm.gen += 1;
            for (clist.items) |t| {
                const inst = vm.re.code[t.pc];
                if (inst.op == .match) {
                    const end = t.caps[1];
                    if (end > vm.best_end) {
                        vm.best_end = end;
                        vm.best = t.caps;
                    }
                    continue;
                }
                if (pos < vm.s.len and vm.re.sets[inst.arg].isSet(vm.s[pos])) try vm.add(
                    &nlist,
                    inst.x,
                    t.caps,
                    pos + 1,
                );
            }
            if (pos >= vm.s.len) break;
            clist = nlist;
        }
    }
};

/// Whether a word assertion holds between `s[pos - 1]` and `s[pos]`.
fn wordHolds(s: Bytes, pos: u32, kind: u32) bool {
    assert(s.len <= max_len);
    assert(pos <= s.len);
    const before = pos > 0 and Vm.wordChar(s[pos - 1]);
    const after = pos < s.len and Vm.wordChar(s[pos]);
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
/// assertions still reading the whole string.
pub fn searchAt(a: Allocator, re: Regex, s: Bytes, from: u32) Error!?[]const ?Span {
    assert(s.len <= max_len);
    const ncap = (re.groups + 1) * 2;
    const marks = try a.alloc(u32, re.code.len);
    assert(marks.len == re.code.len);
    @memset(marks, 0);
    var vm: Vm = .{ .a = a, .re = re, .s = s, .marks = marks, .ncap = ncap };
    var start: u32 = @intCast(from);
    while (start <= s.len) : (start += 1) {
        if (re.backrefs) {
            if (try backtrack(a, re, s, start)) |caps| return try spans(a, re, caps);
            continue;
        }
        try vm.run(start);
        if (vm.best) |caps| return try spans(a, re, caps);
    }
    return null;
}

/// Each group's span from a match's captures, null for an unset group.
fn spans(a: Allocator, re: Regex, caps: []const i32) Error![]const ?Span {
    assert(caps.len == (re.groups + 1) * 2);
    const out = try a.alloc(?Span, re.groups + 1);
    for (out, 0..) |*o, k| {
        const lo = caps[k * 2];
        const hi = caps[k * 2 + 1];
        o.* = if (lo < 0 or hi < 0) null else .{
            .start = @intCast(lo),
            .end = @intCast(hi),
        };
    }
    assert(out.len == re.groups + 1);
    return out;
}
