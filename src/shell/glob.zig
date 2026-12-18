//! Shell pattern matching: `*`, `?`, bracket expressions, and with `extglob` the forms
//! `?(...)`, `*(...)`, `+(...)`, `@(...)` and `!(...)`. POSIX.1-2024 section 2.14 and the
//! bash 5.3 Reference Manual, section 3.5.8.1.
//!
//! A pattern compiles through a postfix form to a Thompson automaton, which runs over the
//! subject one character at a time with no backtracking or recursion. Characters decode as
//! UTF-8, and a byte that starts no valid sequence stands for itself. Quoted characters,
//! and characters after an unquoted backslash, match only themselves.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Error = error{ OutOfMemory, Limit };

/// One decoded character: a code point, or 0x110000 plus an invalid byte.
const Char = u32;

/// Decodes the character at `i`. In a byte locale each byte is one character.
fn decode(s: Bytes, i: u32, bytes: bool) struct { c: Char, len: u32 } {
    assert(s.len <= max_len);
    assert(i < s.len);
    if (bytes and s[i] >= 0x80) return .{ .c = 0x110000 + @as(Char, s[i]), .len = 1 };
    const n = std.unicode.utf8ByteSequenceLength(s[i]) catch return .{
        .c = 0x110000 + @as(Char, s[i]),
        .len = 1,
    };
    if (i + n > s.len) return .{ .c = 0x110000 + @as(Char, s[i]), .len = 1 };
    const cp = std.unicode.utf8Decode(s[i .. i + n]) catch return .{
        .c = 0x110000 + @as(Char, s[i]),
        .len = 1,
    };
    return .{ .c = cp, .len = n };
}

const Range = struct { lo: Char, hi: Char };
const Class = struct { ranges: []const Range, names: []const Bytes, negate: bool };

const State = union(enum) {
    char: struct { c: Char, out: u32 },
    any: u32,
    class: struct { class: u32, out: u32 },
    split: [2]u32,
    /// Consumes any substring that the automaton at `sub` does not match.
    not: struct { sub: u32, out: u32 },
    submatch,
    match,
};

pub const Pattern = struct {
    states: []const State,
    classes: []const Class,
    start: u32,
    /// The pattern has no special characters: it matches only `text`.
    literal: ?Bytes,
    /// Characters are bytes, as in the C locale, instead of UTF-8 sequences.
    bytes: bool = false,
    /// The pattern is `*` and then ASCII literal text, or that text and then `*`, which
    /// `endsOf` matches without the automaton.
    star: ?Star = null,
    /// The text, when it has no quoted character, which `matches` tries with `simple`.
    text: ?Bytes = null,
};

/// A literal and a `*` before it (`lead`) or after it.
pub const Star = struct { lit: Bytes, lead: bool };

/// The `Star` that `text` is, if any.
fn starOf(text: Bytes, quoted: ?[]const bool, extglob: bool) ?Star {
    assert(text.len <= max_len);
    if (text.len < 2) return null;
    const lead = text[0] == '*' and (if (quoted) |q| !q[0] else true);
    const last = text.len - 1;
    const trail = text[last] == '*' and (if (quoted) |q| !q[last] else true);
    if (lead == trail) return null;
    const lit = if (lead) text[1..] else text[0..last];
    const lit_quoted = if (quoted) |q| (if (lead) q[1..] else q[0..last]) else null;
    if (special(lit, lit_quoted, extglob)) return null;
    for (lit) |c| if (c >= 0x80 or c == '\\' or c == '(' or c == ')' or c == '|') return null;
    assert(lit.len > 0);
    return .{ .lit = lit, .lead = lead };
}

/// How a pattern reads its text.
pub const Mode = struct {
    /// The `extglob` forms are special.
    extglob: bool = false,
    /// Characters are bytes, as in the C locale.
    bytes: bool = false,
};

/// Reports whether the pattern has an unquoted special character.
pub fn special(text: Bytes, quoted: ?[]const bool, extglob: bool) bool {
    assert(text.len <= max_len);
    var i: u32 = 0;
    // A `[` makes a pattern only with a `]` after it, as bash's glob_pattern_p reads it.
    var open = false;
    while (i < text.len) : (i += 1) {
        if (quoted != null and quoted.?[i]) continue;
        switch (text[i]) {
            '*', '?' => return true,
            '[' => open = true,
            ']' => if (open) return true,
            '\\' => i += 1,
            '+', '@', '!' => if (extglob and i + 1 < text.len and text[i + 1] == '(') return true,
            else => {},
        }
    }
    return false;
}

const Tok = union(enum) {
    char: Char,
    any,
    star,
    class: u32,
    /// Opens a group of an extended pattern: `?`, `*`, `+`, `@` or `!`.
    open: u8,
    alt,
    close,
};

/// Splits a pattern into tokens. A bracket expression that does not close is literal.
fn tokenize(
    arena: Allocator,
    text: Bytes,
    quoted: ?[]const bool,
    mode: Mode,
    classes: *std.ArrayList(Class),
) Error![]Tok {
    assert(text.len <= max_len);
    var out: std.ArrayList(Tok) = .empty;
    var depth: u32 = 0;
    var i: u32 = 0;
    while (i < text.len) {
        const q = quoted != null and quoted.?[i];
        const c = text[i];
        if (!q and c == '\\' and i + 1 < text.len) {
            const d = decode(text, i + 1, mode.bytes);
            try out.append(arena, .{ .char = d.c });
            assert(out.items.len > 0);
            assert(out.items.len > 0);
            i += 1 + d.len;
            continue;
        }
        if (!q and mode.extglob and i + 1 < text.len and text[i + 1] == '(' and std.mem.findScalar(
            u8,
            "?*+@!",
            c,
        ) != null) {
            try out.append(arena, .{ .open = c });
            depth += 1;
            i += 2;
            continue;
        }
        if (!q and depth > 0 and (c == '|' or c == ')')) {
            try out.append(arena, if (c == '|') .alt else .close);
            if (c == ')') depth -= 1;
            i += 1;
            continue;
        }
        if (!q and (c == '*' or c == '?')) {
            try out.append(arena, if (c == '*') .star else .any);
            i += 1;
            continue;
        }
        if (!q and c == '[') {
            if (try bracket(arena, text, quoted, i, mode.bytes)) |b| {
                try classes.append(arena, b.class);
                try out.append(arena, .{ .class = @intCast(classes.items.len - 1) });
                i = b.end;
                continue;
            }
        }
        const d = decode(text, i, mode.bytes);
        try out.append(arena, .{ .char = d.c });
        i += d.len;
    }
    if (depth != 0) return error.Limit;
    return out.items;
}

const named = [_]Bytes{
    "alnum", "alpha", "blank", "cntrl", "digit",  "graph", "lower",
    "print", "punct", "space", "upper", "xdigit", "word",
};

/// Parses `[...]` at `start`. Returns null when it does not close.
fn bracket(
    arena: Allocator,
    text: Bytes,
    quoted: ?[]const bool,
    start: u32,
    bytes: bool,
) Error!?struct { class: Class, end: u32 } {
    assert(text.len <= max_len);
    var i = start + 1;
    var negate = false;
    if (i < text.len and (text[i] == '!' or text[i] == '^') and !(quoted != null and quoted.?[i])) {
        negate = true;
        i += 1;
    }
    var ranges: std.ArrayList(Range) = .empty;
    var names: std.ArrayList(Bytes) = .empty;
    var first = true;
    while (i < text.len) {
        const q = quoted != null and quoted.?[i];
        if (!q and text[i] == ']' and !first) {
            return .{
                .class = .{ .ranges = ranges.items, .names = names.items, .negate = negate },
                .end = i + 1,
            };
        }
        first = false;
        if (!q and std.mem.startsWith(u8, text[i..], "[:")) {
            if (std.mem.find(u8, text[i + 2 ..], ":]")) |e| {
                try names.append(arena, text[i + 2 .. i + 2 + e]);
                assert(names.items.len > 0);
                assert(names.items.len > 0);
                i += @intCast(e + 4);
                continue;
            }
        }
        var lo_at = i;
        if (!q and text[i] == '\\' and i + 1 < text.len) lo_at = i + 1;
        const lo = decode(text, lo_at, bytes);
        i = lo_at + lo.len;
        var hi = lo.c;
        // A quoted `-` stands for itself, so `[C\-D]` holds three characters.
        const dash_quoted = quoted != null and i < text.len and quoted.?[i];
        if (i + 1 < text.len and text[i] == '-' and text[i + 1] != ']' and !dash_quoted) {
            var hi_at = i + 1;
            if (text[hi_at] == '\\' and hi_at + 1 < text.len) hi_at += 1;
            const h = decode(text, hi_at, bytes);
            hi = h.c;
            i = hi_at + h.len;
        }
        try ranges.append(arena, .{ .lo = lo.c, .hi = hi });
    }
    return null;
}

fn inClass(class: Class, c: Char, nocase: bool) bool {
    var hit = false;
    for (class.ranges) |r| {
        if (c >= r.lo and c <= r.hi) hit = true;
        if (nocase and c < 128) {
            const l = std.ascii.toLower(@intCast(c));
            const u = std.ascii.toUpper(@intCast(c));
            if ((l >= r.lo and l <= r.hi) or (u >= r.lo and u <= r.hi)) hit = true;
        }
    }
    for (class.names) |n| if (namedClass(n, c)) {
        hit = true;
    };
    return hit != class.negate;
}

fn namedClass(name: Bytes, c: Char) bool {
    assert(name.len <= max_len);
    if (c >= 128) return std.mem.eql(u8, name, "alpha") or std.mem.eql(u8, name, "alnum") or
        std.mem.eql(
            u8,
            name,
            "print",
        ) or std.mem.eql(u8, name, "graph") or std.mem.eql(u8, name, "word");
    const b: u8 = @intCast(c);
    const eq = std.mem.eql;
    if (eq(u8, name, "alnum")) return std.ascii.isAlphanumeric(b);
    if (eq(u8, name, "alpha")) return std.ascii.isAlphabetic(b);
    if (eq(u8, name, "blank")) return b == ' ' or b == '\t';
    if (eq(u8, name, "cntrl")) return std.ascii.isControl(b);
    if (eq(u8, name, "digit")) return std.ascii.isDigit(b);
    if (eq(u8, name, "graph")) return b > 32 and b < 127;
    if (eq(u8, name, "lower")) return std.ascii.isLower(b);
    if (eq(u8, name, "print")) return b >= 32 and b < 127;
    if (eq(u8, name, "punct")) return b > 32 and b < 127 and !std.ascii.isAlphanumeric(b);
    if (eq(u8, name, "space")) return std.ascii.isWhitespace(b);
    if (eq(u8, name, "upper")) return std.ascii.isUpper(b);
    if (eq(u8, name, "xdigit")) return std.ascii.isHex(b);
    if (eq(u8, name, "word")) return std.ascii.isAlphanumeric(b) or b == '_';
    return false;
}

const Post = union(enum) { tok: Tok, cat, alt, empty, group: u8 };

/// Orders tokens in postfix with explicit concatenation, as Thompson's construction reads.
fn postfix(arena: Allocator, toks: []const Tok) Error![]Post {
    assert(toks.len <= max_len);
    const Saved = struct { nalt: u32, natom: u32, op: u8 };
    var out: std.ArrayList(Post) = .empty;
    var stack: std.ArrayList(Saved) = .empty;
    var nalt: u32 = 0;
    var natom: u32 = 0;
    for (toks) |t| switch (t) {
        .open => |op| {
            if (natom > 1) {
                natom -= 1;
                try out.append(arena, .cat);
                assert(out.items.len > 0);
            }
            try stack.append(arena, .{ .nalt = nalt, .natom = natom, .op = op });
            nalt = 0;
            natom = 0;
        },
        .alt, .close => {
            if (natom == 0) {
                try out.append(arena, .empty);
                natom = 1;
            }
            while (natom > 1) : (natom -= 1) try out.append(arena, .cat);
            natom = 0;
            nalt += 1;
            if (t == .alt) continue;
            while (nalt > 1) : (nalt -= 1) try out.append(arena, .alt);
            const saved = stack.pop() orelse return error.Limit;
            nalt = saved.nalt;
            natom = saved.natom;
            try out.append(arena, .{ .group = saved.op });
            natom += 1;
        },
        else => {
            if (natom > 1) {
                natom -= 1;
                try out.append(arena, .cat);
            }
            try out.append(arena, .{ .tok = t });
            natom += 1;
        },
    };
    if (natom == 0) try out.append(arena, .empty);
    while (natom > 1) : (natom -= 1) try out.append(arena, .cat);
    assert(stack.items.len == 0);
    return out.items;
}

const Frag = struct { start: u32, outs: std.ArrayList(u32) };

/// Compiles a pattern. `quoted` marks characters that match only themselves.
pub fn compile(arena: Allocator, text: Bytes, quoted: ?[]const bool, extglob: bool) Error!Pattern {
    assert(text.len <= max_len);
    assert(quoted == null or quoted.?.len <= max_len);
    return compileIn(arena, text, quoted, .{ .extglob = extglob });
}

/// Compiles a pattern that reads its text as `mode` says.
pub fn compileIn(arena: Allocator, text: Bytes, quoted: ?[]const bool, mode: Mode) Error!Pattern {
    assert(text.len <= max_len);
    const extglob = mode.extglob;
    if (!special(text, quoted, extglob) and std.mem.findScalar(u8, text, '\\') == null) {
        return .{ .states = &.{}, .classes = &.{}, .start = 0, .literal = text };
    }
    var classes: std.ArrayList(Class) = .empty;
    // An extended group that does not close leaves the pattern's characters plain.
    const toks = tokenize(arena, text, quoted, mode, &classes) catch |e| switch (e) {
        error.Limit => try tokenize(arena, text, quoted, .{ .bytes = mode.bytes }, &classes),
        else => return e,
    };
    const post = try postfix(arena, toks);
    var states: std.ArrayList(State) = .empty;
    var frags: std.ArrayList(Frag) = .empty;
    for (post) |p| try build(arena, &states, &frags, p);
    var whole = frags.pop() orelse return error.Limit;
    assert(frags.items.len == 0);
    try states.append(arena, .match);
    assert(states.items.len > 0);
    patch(states.items, whole.outs.items, @intCast(states.items.len - 1));
    whole.outs.clearRetainingCapacity();
    return .{
        .states = states.items,
        .classes = classes.items,
        .start = whole.start,
        .literal = null,
        .bytes = mode.bytes,
        .star = starOf(text, quoted, extglob),
        .text = if (quoted == null or std.mem.findScalar(bool, quoted.?, true) == null)
            text
        else
            null,
    };
}

/// Points each dangling exit at `to`. An exit is a state index times two plus its slot.
fn patch(states: []State, outs: []const u32, to: u32) void {
    assert(states.len <= max_len);
    assert(outs.len <= max_len);
    for (outs) |o| {
        const s = &states[o >> 1];
        switch (s.*) {
            .char => |*c| c.out = to,
            .any => |*a| a.* = to,
            .class => |*c| c.out = to,
            .split => |*sp| sp[o & 1] = to,
            .not => |*n| n.out = to,
            .submatch, .match => unreachable,
        }
    }
}

fn add(arena: Allocator, states: *std.ArrayList(State), s: State) Error!u32 {
    if (states.items.len >= 1 << 20) return error.Limit;
    try states.append(arena, s);
    assert(states.items.len > 0);
    return @intCast(states.items.len - 1);
}

fn single(arena: Allocator, at: u32, slot: u32) Error!std.ArrayList(u32) {
    var outs: std.ArrayList(u32) = .empty;
    try outs.append(arena, at * 2 + slot);
    assert(outs.items.len > 0);
    return outs;
}

fn build(
    arena: Allocator,
    states: *std.ArrayList(State),
    frags: *std.ArrayList(Frag),
    p: Post,
) Error!void {
    switch (p) {
        .tok => |t| {
            const s = switch (t) {
                .char => |c| try add(arena, states, .{ .char = .{ .c = c, .out = 0 } }),
                .any => try add(arena, states, .{ .any = 0 }),
                .class => |c| try add(arena, states, .{ .class = .{ .class = c, .out = 0 } }),
                .star => {
                    const sp = try add(arena, states, .{ .split = .{ 0, 0 } });
                    const a = try add(arena, states, .{ .any = sp });
                    states.items[sp] = .{ .split = .{ a, 0 } };
                    return frags.append(arena, .{ .start = sp, .outs = try single(arena, sp, 1) });
                },
                else => unreachable,
            };
            try frags.append(arena, .{ .start = s, .outs = try single(arena, s, 0) });
            assert(frags.items.len > 0);
            assert(frags.items.len > 0);
        },
        .empty => {
            const s = try add(arena, states, .{ .split = .{ 0, 0 } });
            var outs = try single(arena, s, 0);
            try outs.append(arena, s * 2 + 1);
            assert(outs.items.len > 0);
            try frags.append(arena, .{ .start = s, .outs = outs });
        },
        .cat => {
            const b = frags.pop().?;
            var a = frags.pop().?;
            patch(states.items, a.outs.items, b.start);
            a.outs = b.outs;
            try frags.append(arena, a);
        },
        .alt => {
            const b = frags.pop().?;
            var a = frags.pop().?;
            const s = try add(arena, states, .{ .split = .{ a.start, b.start } });
            try a.outs.appendSlice(arena, b.outs.items);
            try frags.append(arena, .{ .start = s, .outs = a.outs });
        },
        .group => |op| try group(arena, states, frags, op),
    }
}

fn group(
    arena: Allocator,
    states: *std.ArrayList(State),
    frags: *std.ArrayList(Frag),
    op: u8,
) Error!void {
    var e = frags.pop().?;
    switch (op) {
        '@' => return frags.append(arena, e),
        '?' => {
            const s = try add(arena, states, .{ .split = .{ e.start, 0 } });
            try e.outs.append(arena, s * 2 + 1);
            assert(e.outs.items.len > 0);
            assert(e.outs.items.len > 0);
            return frags.append(arena, .{ .start = s, .outs = e.outs });
        },
        '*', '+' => {
            const s = try add(arena, states, .{ .split = .{ e.start, 0 } });
            patch(states.items, e.outs.items, s);
            const start = if (op == '*') s else e.start;
            return frags.append(arena, .{ .start = start, .outs = try single(arena, s, 1) });
        },
        '!' => {
            const sub = try add(arena, states, .submatch);
            patch(states.items, e.outs.items, sub);
            const n = try add(arena, states, .{ .not = .{ .sub = e.start, .out = 0 } });
            return frags.append(arena, .{ .start = n, .outs = try single(arena, n, 1) });
        },
        else => unreachable,
    }
}

fn sameChar(a: Char, b: Char, nocase: bool) bool {
    if (a == b) return true;
    assert(a != b);
    if (!nocase or a >= 128 or b >= 128) return false;
    return std.ascii.toLower(@intCast(a)) == std.ascii.toLower(@intCast(b));
}

/// The threads of one step, with a mark per state so each joins once.
const Set = struct {
    list: std.ArrayList(u32) = .empty,
    marks: []u32,
    generation: u32 = 1,

    fn reset(set: *Set) void {
        assert(set.list.items.len <= set.marks.len);
        assert(set.generation > 0);
        set.list.clearRetainingCapacity();
        assert(set.list.items.len == 0);
        set.generation += 1;
    }
};

const Delayed = struct { pos: u32, state: u32 };

/// The run of one automaton over the subject from one position.
const Run = struct {
    arena: Allocator,
    p: Pattern,
    s: Bytes,
    nocase: bool,
    /// Accept at `submatch`, as the inner automaton of `!(...)` does.
    inner: bool,
    later: std.ArrayList(Delayed) = .empty,
    work: std.ArrayList(u32) = .empty,

    /// Adds `start` and every state its empty moves reach to `set`.
    fn close(r: *Run, set: *Set, start: u32, pos: u32, ends: *std.ArrayList(u32)) Error!void {
        assert(r.s.len <= max_len);
        assert(r.work.items.len <= max_len);
        r.work.clearRetainingCapacity();
        assert(r.work.items.len == 0);
        try r.work.append(r.arena, start);
        while (r.work.pop()) |id| {
            if (set.marks[id] == set.generation) continue;
            set.marks[id] = set.generation;
            switch (r.p.states[id]) {
                .split => |sp| {
                    try r.work.append(r.arena, sp[1]);
                    try r.work.append(r.arena, sp[0]);
                },
                .match => if (!r.inner) try ends.append(r.arena, pos),
                .submatch => if (r.inner) try ends.append(r.arena, pos),
                .not => |n| if (!r.inner) try r.negated(n.sub, n.out, pos),
                else => try set.list.append(r.arena, id),
            }
        }
    }

    /// Schedules `out` at every later position the inner automaton does not reach.
    fn negated(r: *Run, sub: u32, out: u32, pos: u32) Error!void {
        assert(r.s.len <= max_len);
        assert(r.work.items.len <= max_len);
        var inner: Run = .{
            .arena = r.arena,
            .p = r.p,
            .s = r.s,
            .nocase = r.nocase,
            .inner = true,
        };
        var hit: std.ArrayList(u32) = .empty;
        try inner.simulate(sub, pos, &hit);
        var i = pos;
        while (true) {
            if (std.mem.findScalar(u32, hit.items, i) == null) try r.later.append(
                r.arena,
                .{ .pos = i, .state = out },
            );
            if (i >= r.s.len) break;
            assert(i < r.s.len);
            i += decode(r.s, i, r.p.bytes).len;
        }
    }

    fn accepts(r: *Run, id: u32, c: Char) bool {
        assert(r.s.len <= max_len);
        assert(r.work.items.len <= max_len);
        return switch (r.p.states[id]) {
            .char => |ch| sameChar(ch.c, c, r.nocase),
            .any => true,
            .class => |cl| inClass(r.p.classes[cl.class], c, r.nocase),
            else => false,
        };
    }

    fn next(r: *Run, id: u32) u32 {
        assert(r.s.len <= max_len);
        assert(r.work.items.len <= max_len);
        return switch (r.p.states[id]) {
            .char => |ch| ch.out,
            .any => |a| a,
            .class => |cl| cl.out,
            else => unreachable,
        };
    }

    /// Records in `ends` each position `j` where the automaton accepts `s[from..j]`.
    fn simulate(r: *Run, start: u32, from: u32, ends: *std.ArrayList(u32)) Error!void {
        assert(r.s.len <= max_len);
        assert(r.work.items.len <= max_len);
        const marks = try r.arena.alloc(u32, r.p.states.len * 2);
        assert(marks.len == r.p.states.len * 2);
        @memset(marks, 0);
        var cur: Set = .{ .marks = marks[0..r.p.states.len] };
        var nxt: Set = .{ .marks = marks[r.p.states.len..] };
        try r.close(&cur, start, from, ends);
        var pos = from;
        while (true) {
            try r.joinLater(&cur, pos, ends);
            if (pos >= r.s.len) break;
            if (cur.list.items.len == 0 and r.later.items.len == 0) break;
            const d = decode(r.s, pos, r.p.bytes);
            nxt.reset();
            const npos = pos + d.len;
            for (cur.list.items) |id| if (r.accepts(id, d.c)) try r.close(
                &nxt,
                r.next(id),
                npos,
                ends,
            );
            std.mem.swap(Set, &cur, &nxt);
            pos = npos;
        }
    }

    fn joinLater(r: *Run, set: *Set, pos: u32, ends: *std.ArrayList(u32)) Error!void {
        assert(r.s.len <= max_len);
        assert(r.work.items.len <= max_len);
        var i: u32 = 0;
        while (i < r.later.items.len) {
            const d = r.later.items[i];
            if (d.pos != pos) {
                i += 1;
                continue;
            }
            _ = r.later.swapRemove(i);
            try r.close(set, d.state, pos, ends);
        }
    }
};

/// Appends to `ends` each position `j` such that the pattern matches `s[from..j]`.
pub fn endsOf(
    arena: Allocator,
    p: Pattern,
    s: Bytes,
    from: u32,
    nocase: bool,
    out: *std.ArrayList(u32),
) Error!void {
    assert(s.len <= max_len);
    assert(from <= s.len);
    if (p.literal) |lit| {
        const rest = s[from..];
        assert(rest.len <= s.len);
        if (rest.len < lit.len) return;
        for (lit, rest[0..lit.len]) |a, b| if (!sameChar(a, b, nocase)) return;
        return out.append(arena, from + @as(u32, @intCast(lit.len)));
    }
    // In ASCII text every byte is a character, so a star's ends are where its literal is.
    if (p.star) |st| if (p.bytes or for (s[from..]) |c| {
        if (c >= 0x80) break false;
    } else true) return starEnds(arena, st, s, from, nocase, out);
    var r: Run = .{ .arena = arena, .p = p, .s = s, .nocase = nocase, .inner = false };
    try r.simulate(p.start, from, out);
}

/// Matches a pattern of ASCII literals, `*`, `?` and plain bracket sets against `s` without
/// compiling it, by the star backtracking of a wildcard match. Returns null for any other
/// pattern, which the automaton then runs: a backslash, an extglob or class form, a quoted
/// special character, a byte past ASCII on either side, or a bracket set under `nocase`.
pub fn simple(text: Bytes, quoted: ?[]const bool, s: Bytes, nocase: bool) ?bool {
    assert(text.len <= max_len);
    assert(s.len <= max_len);
    for (text, 0..) |c, k| {
        if (c >= 0x80 or c == '\\' or c == '(' or c == '|') return null;
        const q = if (quoted) |qs| qs[k] else false;
        if (q and std.mem.findScalar(u8, "*?[]-!^", c) != null) return null;
        if (!q and c == '[' and nocase) return null;
    }
    for (s) |c| if (c >= 0x80) return null;
    const m: u32 = @intCast(text.len);
    const n: u32 = @intCast(s.len);
    var p: u32 = 0;
    var i: u32 = 0;
    var star: ?u32 = null;
    var resume_at: u32 = 0;
    // Each failed step after a star moves its resume point one byte, so the loop ends.
    const bound = (@as(u64, n) + 1) * (@as(u64, m) + 2);
    var steps: u64 = 0;
    while (steps < bound) : (steps += 1) {
        if (i < n) {
            if (p < m and text[p] == '*') {
                star = p;
                p += 1;
                resume_at = i;
                continue;
            }
            if (p < m) {
                const step = simpleStep(text, p, s[i], nocase) orelse return null;
                if (step.ok) {
                    p += step.len;
                    i += 1;
                    continue;
                }
            }
            const st = star orelse return false;
            p = st + 1;
            resume_at += 1;
            i = resume_at;
            continue;
        }
        while (p < m and text[p] == '*') p += 1;
        return p == m;
    }
    unreachable;
}

/// Whether the token of `text` at `p` matches byte `c`, and its length. Null when the token
/// is a bracket set that `simple` leaves to the automaton.
fn simpleStep(text: Bytes, p: u32, c: u8, nocase: bool) ?struct { ok: bool, len: u32 } {
    assert(p < text.len);
    assert(c < 0x80);
    const t = text[p];
    if (t == '?') return .{ .ok = true, .len = 1 };
    if (t != '[') return .{ .ok = sameChar(t, c, nocase), .len = 1 };
    var k = p + 1;
    const negate = k < text.len and (text[k] == '!' or text[k] == '^');
    if (negate) k += 1;
    if (k >= text.len or text[k] == ']') return null;
    var hit = false;
    while (k < text.len and text[k] != ']') {
        const lo = text[k];
        if (lo == '[') return null;
        if (k + 2 < text.len and text[k + 1] == '-' and text[k + 2] != ']') {
            const hi = text[k + 2];
            if (hi == '[' or hi < lo) return null;
            hit = hit or (c >= lo and c <= hi);
            k += 3;
        } else {
            hit = hit or c == lo;
            k += 1;
        }
    }
    if (k >= text.len) return null;
    assert(text[k] == ']');
    return .{ .ok = hit != negate, .len = k + 1 - p };
}

/// The ends of the matches of `st` in `s` that start at `from`: after each occurrence of
/// the literal for `*LIT`, and anywhere past a leading literal for `LIT*`.
fn starEnds(
    arena: Allocator,
    st: Star,
    s: Bytes,
    from: u32,
    nocase: bool,
    out: *std.ArrayList(u32),
) Error!void {
    assert(from <= s.len);
    assert(st.lit.len > 0);
    const n: u32 = @intCast(s.len);
    const len: u32 = @intCast(st.lit.len);
    if (n - from < len) return;
    if (!st.lead) {
        for (st.lit, s[from..][0..len]) |a, b| if (!sameChar(a, b, nocase)) return;
        try out.ensureUnusedCapacity(arena, n - from - len + 1);
        for (from + len..n + 1) |e| out.appendAssumeCapacity(@intCast(e));
        return;
    }
    var e = from + len;
    while (e <= n) : (e += 1) {
        const same = for (st.lit, s[e - len .. e]) |a, b| {
            if (!sameChar(a, b, nocase)) break false;
        } else true;
        if (same) try out.append(arena, e);
    }
}

/// Reports whether the pattern matches all of `s`.
pub fn matches(arena: Allocator, p: Pattern, s: Bytes, nocase: bool) Error!bool {
    assert(s.len <= max_len);
    if (p.text) |t| if (simple(t, null, s, nocase)) |hit| return hit;
    var out: std.ArrayList(u32) = .empty;
    try endsOf(arena, p, s, 0, nocase, &out);
    return std.mem.findScalar(u32, out.items, @intCast(s.len)) != null;
}
