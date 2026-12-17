//! The regular expression engine behind `_sre`. It runs the code that CPython's `re`
//! compiler emits (`re/_compiler.py`, magic 20230612) over a subject of bytes or code
//! points, and follows the design of RustPython's port of CPython's `sre`
//! (`crates/sre_engine/src/engine.rs` at RustPython `b20b72c`, MIT).
//!
//! The matcher never calls itself. A context that needs a sub-match pushes itself on an
//! explicit stack and resumes at its `jump` with the sub-match's result, as CPython's
//! `sre_lib.h` does with its `DO_JUMP` macros. Every opcode and every scanned character
//! charges fuel, so a catastrophic pattern ends at the machine's fuel limit. The stacks
//! live in the machine's allocator and stop at `max_stack_bytes` with MemoryError.
//!
//! Unit items of a single-character repeat run through `matchOne` rather than a nested
//! match, since the compiler emits only single-character opcodes there. Locale-aware
//! opcodes treat the locale as the C locale, whose classes and cases are ASCII.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const uni = @import("sre_unicode.zig");

const Vm = vm_mod.Vm;
const Err = vm_mod.Err;

comptime {
    // A BIGCHARSET's block indices are bytes packed into code words in native order, and
    // `_compiler.py` packs them with `sys.byteorder`, which is little on every host.
    assert(builtin.cpu.arch.endian() == .little);
}

pub const magic: u32 = 20230612;
pub const maxrepeat: u32 = 0xffff_ffff;
pub const maxgroups: u32 = 0x3fff_ffff;
const none_pos: u32 = 0xffff_ffff;
const no_repeat: u32 = 0xffff_ffff;

/// The bytes the marks, repeat and context stacks of one state may hold together.
const max_stack_bytes: usize = 64 << 20;

/// Opcodes, as `re/_constants.py` numbers them.
pub const op = struct {
    pub const failure: u32 = 0;
    pub const success: u32 = 1;
    pub const any: u32 = 2;
    pub const any_all: u32 = 3;
    pub const assert_: u32 = 4;
    pub const assert_not: u32 = 5;
    pub const at: u32 = 6;
    pub const branch: u32 = 7;
    pub const category: u32 = 8;
    pub const charset: u32 = 9;
    pub const bigcharset: u32 = 10;
    pub const groupref: u32 = 11;
    pub const groupref_exists: u32 = 12;
    pub const in_: u32 = 13;
    pub const info: u32 = 14;
    pub const jump: u32 = 15;
    pub const literal: u32 = 16;
    pub const mark: u32 = 17;
    pub const max_until: u32 = 18;
    pub const min_until: u32 = 19;
    pub const not_literal: u32 = 20;
    pub const negate: u32 = 21;
    pub const range: u32 = 22;
    pub const repeat: u32 = 23;
    pub const repeat_one: u32 = 24;
    pub const subpattern: u32 = 25;
    pub const min_repeat_one: u32 = 26;
    pub const atomic_group: u32 = 27;
    pub const possessive_repeat: u32 = 28;
    pub const possessive_repeat_one: u32 = 29;
    pub const groupref_ignore: u32 = 30;
    pub const in_ignore: u32 = 31;
    pub const literal_ignore: u32 = 32;
    pub const not_literal_ignore: u32 = 33;
    pub const groupref_loc_ignore: u32 = 34;
    pub const in_loc_ignore: u32 = 35;
    pub const literal_loc_ignore: u32 = 36;
    pub const not_literal_loc_ignore: u32 = 37;
    pub const groupref_uni_ignore: u32 = 38;
    pub const in_uni_ignore: u32 = 39;
    pub const literal_uni_ignore: u32 = 40;
    pub const not_literal_uni_ignore: u32 = 41;
    pub const range_uni_ignore: u32 = 42;
    pub const count: u32 = 43;
};

const at_code = struct {
    const beginning: u32 = 0;
    const beginning_line: u32 = 1;
    const beginning_string: u32 = 2;
    const boundary: u32 = 3;
    const non_boundary: u32 = 4;
    const end: u32 = 5;
    const end_line: u32 = 6;
    const end_string: u32 = 7;
    const loc_boundary: u32 = 8;
    const loc_non_boundary: u32 = 9;
    const uni_boundary: u32 = 10;
    const uni_non_boundary: u32 = 11;
};

const info_prefix: u32 = 1;
const info_literal: u32 = 2;
const info_charset: u32 = 4;

// Character classes and cases.

fn isWord(c: u32) bool {
    if (c >= 128) return false;
    return c == '_' or std.ascii.isAlphanumeric(@intCast(c));
}

fn isDigit(c: u32) bool {
    return c >= '0' and c <= '9';
}

fn isSpace(c: u32) bool {
    return c == ' ' or (c >= 0x09 and c <= 0x0d);
}

fn inRanges(table: []const uni.Range, c: u32) bool {
    var lo: usize = 0;
    var hi: usize = table.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (table[mid][1] < c) {
            lo = mid + 1;
        } else if (table[mid][0] > c) {
            hi = mid;
        } else return true;
    }
    assert(lo <= table.len);
    return false;
}

fn isUniDigit(c: u32) bool {
    if (c < 0x80) return isDigit(c);
    return inRanges(&uni.decimal, c);
}

fn isUniSpace(c: u32) bool {
    if (c < 0x80) return isSpace(c) or (c >= 0x1c and c <= 0x1f);
    return inRanges(&uni.space, c);
}

fn isUniLinebreak(c: u32) bool {
    return switch (c) {
        0x0a...0x0d, 0x1c...0x1e, 0x85, 0x2028, 0x2029 => true,
        else => false,
    };
}

fn isUniWord(c: u32) bool {
    if (c < 0x80) return isWord(c);
    return inRanges(&uni.alnum, c);
}

/// The lower and upper deltas of `c`, from the case runs.
fn caseDeltas(c: u32) [2]i32 {
    var lo: usize = 0;
    var hi: usize = uni.case_runs.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const run = uni.case_runs[mid];
        const start: u32 = @intCast(run[0]);
        if (c < start) {
            hi = mid;
        } else if (c >= start + @as(u32, @intCast(run[1]))) {
            lo = mid + 1;
        } else {
            if ((c - start) % 2 == 0) return .{ run[2], run[3] };
            return .{ run[4], run[5] };
        }
    }
    assert(lo <= uni.case_runs.len);
    return .{ 0, 0 };
}

fn shifted(c: u32, delta: i32) u32 {
    return @intCast(@as(i64, c) + delta);
}

pub fn lowerAscii(c: u32) u32 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

fn upperAscii(c: u32) u32 {
    return if (c >= 'a' and c <= 'z') c - 32 else c;
}

pub fn lowerUni(c: u32) u32 {
    if (c < 0x80) return lowerAscii(c);
    return shifted(c, caseDeltas(c)[0]);
}

pub fn upperUni(c: u32) u32 {
    if (c < 0x80) return upperAscii(c);
    return shifted(c, caseDeltas(c)[1]);
}

pub fn isCasedAscii(c: u32) bool {
    return c < 128 and std.ascii.isAlphabetic(@intCast(c));
}

pub fn isCasedUni(c: u32) bool {
    return lowerUni(c) != c or upperUni(c) != c;
}

fn category(code: u32, c: u32) bool {
    return switch (code) {
        0 => isDigit(c),
        1 => !isDigit(c),
        2 => isSpace(c),
        3 => !isSpace(c),
        4, 8 => isWord(c),
        5, 9 => !isWord(c),
        6 => c == '\n',
        7 => c != '\n',
        10 => isUniDigit(c),
        11 => !isUniDigit(c),
        12 => isUniSpace(c),
        13 => !isUniSpace(c),
        14 => isUniWord(c),
        15 => !isUniWord(c),
        16 => isUniLinebreak(c),
        17 => !isUniLinebreak(c),
        else => false,
    };
}

/// A pattern's code with reads past its end returning FAILURE, so damaged code fails a
/// match instead of reading out of bounds.
pub const Code = struct {
    words: []align(1) const u32,

    fn at(code: Code, i: u32) u32 {
        if (i < code.words.len) return code.words[i];
        return op.failure;
    }

    /// Whether `c` belongs to the set that starts at `i`, as `sre_lib.h` `SRE(charset)`.
    fn charset(code: Code, start: u32, c: u32) bool {
        var ok = true;
        var i = start;
        var steps: u32 = 0;
        while (i < code.words.len and steps < code.words.len) : (steps += 1) {
            switch (code.words[i]) {
                op.failure => return !ok,
                op.category => {
                    if (category(code.at(i + 1), c)) return ok;
                    i += 2;
                },
                op.charset => {
                    if (c < 256 and code.at(i + 1 + (c >> 5)) & (@as(u32, 1) << @intCast(c & 31)) != 0) return ok;
                    i += 9;
                },
                op.bigcharset => {
                    const blocks = code.at(i + 1);
                    if (c < 0x10000) {
                        const word = code.at(i + 2 + (c >> 10));
                        const block = (word >> @intCast(((c >> 8) & 3) * 8)) & 0xff;
                        const bit = block * 256 + (c & 255);
                        if (code.at(i + 2 + 64 + bit / 32) & (@as(u32, 1) << @intCast(bit & 31)) != 0) return ok;
                    }
                    i +|= 2 + 64 +| blocks *| 8;
                },
                op.literal => {
                    if (c == code.at(i + 1)) return ok;
                    i += 2;
                },
                op.negate => {
                    ok = !ok;
                    i += 1;
                },
                op.range => {
                    if (code.at(i + 1) <= c and c <= code.at(i + 2)) return ok;
                    i += 3;
                },
                op.range_uni_ignore => {
                    if (code.at(i + 1) <= c and c <= code.at(i + 2)) return ok;
                    const u = upperUni(c);
                    if (code.at(i + 1) <= u and u <= code.at(i + 2)) return ok;
                    i += 3;
                },
                else => return false,
            }
        }
        return false;
    }

    /// The set test of IN_LOC_IGNORE, as `sre_lib.h` `SRE(charset_loc_ignore)`: the
    /// lowercase in the set, or the uppercase in the set.
    fn charsetLocIgnore(code: Code, start: u32, c: u32) bool {
        const lo = lowerAscii(c);
        if (code.charset(start, lo)) return true;
        const up = upperAscii(c);
        assert(up == c or lo == c or up == lo);
        return up != lo and code.charset(start, up);
    }
};

/// One search or match: the subject's window, the code, and the two flags that bind the
/// top level.
pub const Request = struct {
    code: Code,
    start: u32,
    end: u32,
    match_all: bool = false,
    must_advance: bool = false,
};

const Repeat = struct { count: i64, min: u32, max: u32, code: u32, last: u32, prev: u32 };

const Jump = enum(u8) {
    op,
    assert1,
    assert_not1,
    branch1,
    branch2,
    repeat1,
    until_backtrack,
    max_until2,
    max_until3,
    min_until1,
    min_until2,
    repeat_one1,
    repeat_one2,
    min_repeat_one1,
    min_repeat_one2,
    atomic1,
    possessive1,
    possessive2,
    possessive3,
    possessive4,
};

/// A frame of the matcher: where it stands in the subject and the code, and where it
/// resumes when its sub-match returns.
const Ctx = struct {
    pos: u32,
    code: u32,
    toplevel: bool,
    jump: Jump = .op,
    repeat: u32 = no_repeat,
    count: i64 = -1,
    marks_base: u32 = 0,
};

/// What one step of a frame produced: a sub-match to run, a result for its parent, an
/// opcode dispatch, or another turn of its resume switch.
const Outcome = union(enum) { child: Ctx, done: bool, dispatch, again };

/// The marks, stacks and result of a match. The caller owns `marks`, which holds two
/// slots per group, and calls `deinit` to free the stacks.
pub const State = struct {
    vm: *Vm,
    start: u32 = 0,
    pos: u32 = 0,
    marks: []u32,
    marks_len: u32 = 0,
    lastindex: i32 = -1,
    saved: std.ArrayList(u32) = .empty,
    frames: std.ArrayList(u32) = .empty,
    repeats: std.ArrayList(Repeat) = .empty,
    ctxs: std.ArrayList(Ctx) = .empty,

    pub fn init(vm: *Vm, marks: []u32) State {
        @memset(marks, none_pos);
        return .{ .vm = vm, .marks = marks };
    }

    pub fn deinit(st: *State) void {
        const gpa = st.vm.gpa;
        st.saved.deinit(gpa);
        st.frames.deinit(gpa);
        st.repeats.deinit(gpa);
        st.ctxs.deinit(gpa);
    }

    pub fn reset(st: *State, start: u32) void {
        st.clearMarks();
        st.repeats.clearRetainingCapacity();
        st.ctxs.clearRetainingCapacity();
        st.start = start;
        st.pos = start;
    }

    /// The span of group `g`, counting from 1, or null when it did not take part.
    pub fn group(st: *const State, g: u32) ?[2]u32 {
        const i = 2 * @as(usize, g) -% 2;
        if (g == 0 or i + 1 >= st.marks.len) return null;
        const a = st.marks[i];
        const b = st.marks[i + 1];
        if (a == none_pos or b == none_pos) return null;
        return .{ a, b };
    }

    fn markSpan(st: *const State, g: u32) ?[2]u32 {
        return st.group(g +| 1);
    }

    fn room(st: *State) Err!void {
        const bytes = st.saved.items.len * 4 + st.frames.items.len * 4 +
            st.repeats.items.len * @sizeOf(Repeat) + st.ctxs.items.len * @sizeOf(Ctx);
        if (bytes > max_stack_bytes) return st.vm.raiseMsg(.MemoryError, "regular expression stack overflow");
    }

    fn setMark(st: *State, nr: u32, pos: u32) void {
        if (nr >= st.marks.len) return;
        if (nr & 1 != 0) st.lastindex = @intCast(nr / 2 + 1);
        st.marks[nr] = pos;
        st.marks_len = @max(st.marks_len, nr + 1);
        assert(st.marks_len <= st.marks.len);
    }

    fn clearMarks(st: *State) void {
        @memset(st.marks[0..st.marks_len], none_pos);
        st.marks_len = 0;
        st.lastindex = -1;
        st.saved.clearRetainingCapacity();
        st.frames.clearRetainingCapacity();
    }

    fn push(st: *State) Err!void {
        try st.room();
        const gpa = st.vm.gpa;
        const n = st.marks_len;
        assert(n <= st.marks.len);
        st.frames.append(gpa, @intCast(st.saved.items.len)) catch return st.vm.raiseMsg(.MemoryError, "");
        st.saved.ensureUnusedCapacity(gpa, n + 2) catch return st.vm.raiseMsg(.MemoryError, "");
        st.saved.appendAssumeCapacity(@bitCast(st.lastindex));
        st.saved.appendAssumeCapacity(n);
        st.saved.appendSliceAssumeCapacity(st.marks[0..n]);
    }

    fn restore(st: *State, frame: usize) void {
        assert(frame < st.frames.items.len);
        const at = st.frames.items[frame];
        const n = st.saved.items[at + 1];
        assert(n <= st.marks.len);
        @memcpy(st.marks[0..n], st.saved.items[at + 2 .. at + 2 + n]);
        if (st.marks_len > n) @memset(st.marks[n..st.marks_len], none_pos);
        st.marks_len = n;
        st.lastindex = @bitCast(st.saved.items[at]);
    }

    fn truncate(st: *State, depth: usize) void {
        if (depth >= st.frames.items.len) return;
        st.saved.shrinkRetainingCapacity(st.frames.items[depth]);
        st.frames.shrinkRetainingCapacity(depth);
    }

    fn pop(st: *State) void {
        const n = st.frames.items.len;
        if (n == 0) return;
        st.restore(n - 1);
        st.truncate(n - 1);
    }

    fn popKeep(st: *State) void {
        const n = st.frames.items.len;
        if (n == 0) return;
        st.restore(n - 1);
    }

    fn popDiscard(st: *State) void {
        const n = st.frames.items.len;
        if (n == 0) return;
        st.truncate(n - 1);
    }

    fn restoreTo(st: *State, depth: u32) void {
        if (depth >= st.frames.items.len) return;
        st.restore(depth);
        st.truncate(depth);
    }

    fn pushRepeat(st: *State, r: Repeat) Err!u32 {
        try st.room();
        st.repeats.append(st.vm.gpa, r) catch return st.vm.raiseMsg(.MemoryError, "");
        assert(st.repeats.items.len > 0);
        return @intCast(st.repeats.items.len - 1);
    }

    fn repeatAt(st: *State, id: u32) ?*Repeat {
        if (id >= st.repeats.items.len) return null;
        return &st.repeats.items[id];
    }
};

/// The matcher over a subject whose characters are `T`: `u8` for bytes and ASCII text,
/// `u32` for decoded text.
pub fn Engine(comptime T: type) type {
    comptime assert(T == u8 or T == u32);
    return struct {
        const Self = @This();

        st: *State,
        req: Request,
        s: []const T,

        pub fn init(st: *State, req: Request, s: []const T) Self {
            assert(req.end <= s.len);
            assert(req.start <= req.end);
            return .{ .st = st, .req = req, .s = s };
        }

        fn char(e: *const Self, pos: u32) u32 {
            return e.s[pos];
        }

        fn peek(e: *const Self, ctx: *const Ctx, off: u32) u32 {
            return e.req.code.at(ctx.code +| off);
        }

        fn skipFrom(e: *const Self, ctx: *Ctx, off: u32) void {
            ctx.code = ctx.code +| (e.peek(ctx, off) +| 1);
        }

        fn atEnd(e: *const Self, pos: u32) bool {
            return pos >= e.req.end;
        }

        fn remaining(e: *const Self, pos: u32) u32 {
            assert(pos <= e.req.end);
            return e.req.end - pos;
        }

        fn canSuccess(e: *const Self, ctx: *const Ctx) bool {
            if (!ctx.toplevel) return true;
            if (e.req.match_all and !e.atEnd(ctx.pos)) return false;
            if (e.req.must_advance and ctx.pos == e.req.start) return false;
            return true;
        }

        /// The child frame at `code`, with the parent set to resume at `jump`.
        fn child(ctx: *Ctx, code: u32, jump: Jump) Ctx {
            ctx.jump = jump;
            var c = ctx.*;
            c.code = code;
            c.jump = .op;
            c.count = -1;
            return c;
        }

        /// Whether the single-character item at `code` accepts `c`.
        fn matchOne(e: *const Self, code: u32, c: u32) bool {
            const k = e.req.code;
            const arg = k.at(code +| 1);
            return switch (k.at(code)) {
                op.any => c != '\n',
                op.any_all => true,
                op.literal => arg == c,
                op.not_literal => arg != c,
                op.literal_ignore => arg == lowerAscii(c),
                op.not_literal_ignore => arg != lowerAscii(c),
                op.literal_uni_ignore => arg == lowerUni(c),
                op.not_literal_uni_ignore => arg != lowerUni(c),
                op.literal_loc_ignore => arg == c or arg == lowerAscii(c) or arg == upperAscii(c),
                op.not_literal_loc_ignore => !(arg == c or arg == lowerAscii(c) or arg == upperAscii(c)),
                op.category => category(arg, c),
                op.in_ => k.charset(code +| 2, c),
                op.in_ignore => k.charset(code +| 2, lowerAscii(c)),
                op.in_uni_ignore => k.charset(code +| 2, lowerUni(c)),
                op.in_loc_ignore => k.charsetLocIgnore(code +| 2, c),
                else => false,
            };
        }

        /// Advances `ctx.pos` over at most `max` characters the item at `ctx.code`
        /// accepts, and returns how many it passed.
        fn count(e: *const Self, ctx: *Ctx, max: u32) Err!u32 {
            const from = ctx.pos;
            const limit = from + @min(max, e.remaining(from));
            const k = e.req.code.at(ctx.code);
            if (k == op.any_all) {
                ctx.pos = limit;
            } else {
                while (ctx.pos < limit and e.matchOne(ctx.code, e.char(ctx.pos))) ctx.pos += 1;
            }
            try e.st.vm.charge((ctx.pos - from) / 32);
            assert(ctx.pos <= limit);
            return ctx.pos - from;
        }

        fn atBoundary(e: *const Self, pos: u32, comptime word: fn (u32) bool) ?bool {
            if (pos == 0 and e.atEnd(pos)) return null;
            const that = pos > 0 and word(e.char(pos - 1));
            const this = !e.atEnd(pos) and word(e.char(pos));
            return this != that;
        }

        fn at(e: *const Self, pos: u32, code: u32) bool {
            return switch (code) {
                at_code.beginning, at_code.beginning_string => pos == 0,
                at_code.beginning_line => pos == 0 or e.char(pos - 1) == '\n',
                at_code.end => e.atEnd(pos) or (e.remaining(pos) == 1 and e.char(pos) == '\n'),
                at_code.end_line => e.atEnd(pos) or e.char(pos) == '\n',
                at_code.end_string => e.atEnd(pos),
                at_code.boundary, at_code.loc_boundary => e.atBoundary(pos, isWord) orelse false,
                at_code.non_boundary, at_code.loc_non_boundary => !(e.atBoundary(pos, isWord) orelse false),
                at_code.uni_boundary => e.atBoundary(pos, isUniWord) orelse false,
                at_code.uni_non_boundary => !(e.atBoundary(pos, isUniWord) orelse false),
                else => false,
            };
        }

        fn groupFold(c: u32, kind: u32) u32 {
            return switch (kind) {
                op.groupref_ignore, op.groupref_loc_ignore => lowerAscii(c),
                op.groupref_uni_ignore => lowerUni(c),
                else => c,
            };
        }

        /// GROUPREF and its case-folding forms: the text of the group again.
        fn groupref(e: *const Self, ctx: *Ctx, kind: u32) Err!bool {
            const span = e.st.markSpan(e.peek(ctx, 1)) orelse return false;
            if (span[0] > span[1]) return false;
            try e.st.vm.charge((span[1] - span[0]) / 32);
            var g = span[0];
            while (g < span[1]) : (g += 1) {
                if (e.atEnd(ctx.pos)) return false;
                if (groupFold(e.char(ctx.pos), kind) != groupFold(e.char(g), kind)) return false;
                ctx.pos += 1;
            }
            ctx.code +|= 2;
            return true;
        }

        /// Runs the frames from `root` to a result, as `sre_lib.h` `SRE(match)`.
        pub fn run(e: *Self, start: Ctx) Err!bool {
            const base = e.st.ctxs.items.len;
            var ctx = start;
            var popped = false;
            while (true) {
                try e.st.vm.charge(1);
                var out: Outcome = if (ctx.jump == .op) .dispatch else try e.resumeAt(&ctx, popped);
                while (true) {
                    out = switch (out) {
                        .again => try e.resumeAt(&ctx, popped),
                        .dispatch => try e.dispatch(&ctx),
                        .child, .done => break,
                    };
                }
                switch (out) {
                    .child => |c| {
                        try e.st.room();
                        e.st.ctxs.append(e.st.vm.gpa, ctx) catch return e.st.vm.raiseMsg(.MemoryError, "");
                        ctx = c;
                    },
                    .done => |r| {
                        popped = r;
                        if (e.st.ctxs.items.len == base) return r;
                        ctx = e.st.ctxs.pop().?;
                    },
                    else => unreachable,
                }
            }
        }

        /// The resume switch of a frame whose sub-match returned `popped`.
        fn resumeAt(e: *Self, ctx: *Ctx, popped: bool) Err!Outcome {
            assert(ctx.jump != .op);
            const st = e.st;
            switch (ctx.jump) {
                .op => unreachable,
                .assert1 => {
                    if (!popped) return .{ .done = false };
                    e.skipFrom(ctx, 1);
                },
                .assert_not1 => {
                    if (popped) {
                        st.popDiscard();
                        return .{ .done = false };
                    }
                    st.pop();
                    e.skipFrom(ctx, 1);
                },
                .branch1, .branch2 => return e.resumeBranch(ctx, popped),
                .repeat1 => {
                    st.repeats.shrinkRetainingCapacity(st.repeats.items.len -| 1);
                    return .{ .done = popped };
                },
                .until_backtrack, .max_until2, .max_until3, .min_until1, .min_until2 => {
                    return e.resumeUntil(ctx, popped);
                },
                .repeat_one1, .repeat_one2, .min_repeat_one1, .min_repeat_one2 => {
                    return e.resumeRepeatOne(ctx, popped);
                },
                .atomic1 => {
                    if (!popped) {
                        st.pos = ctx.pos;
                        return .{ .done = false };
                    }
                    e.skipFrom(ctx, 1);
                    ctx.pos = st.pos;
                },
                .possessive1, .possessive2, .possessive3, .possessive4 => {
                    return e.resumePossessive(ctx, popped);
                },
            }
            ctx.jump = .op;
            return .dispatch;
        }

        fn resumeBranch(e: *Self, ctx: *Ctx, popped: bool) Err!Outcome {
            const st = e.st;
            if (ctx.jump == .branch2) {
                if (popped) {
                    st.popDiscard();
                    return .{ .done = true };
                }
                st.popKeep();
                ctx.jump = .branch1;
            }
            assert(ctx.jump == .branch1);
            assert(ctx.count >= 0);
            // Damaged code can push the next branch past every code position.
            if (ctx.count >= e.req.code.words.len) {
                st.popDiscard();
                return .{ .done = false };
            }
            const off: u32 = @intCast(ctx.count);
            const next_len = e.peek(ctx, off);
            if (next_len == 0) {
                st.popDiscard();
                return .{ .done = false };
            }
            st.pos = ctx.pos;
            const c = child(ctx, ctx.code +| off +| 1, .branch2);
            ctx.count += next_len;
            return .{ .child = c };
        }

        fn resumeUntil(e: *Self, ctx: *Ctx, popped: bool) Err!Outcome {
            const st = e.st;
            const rc = st.repeatAt(ctx.repeat) orelse return .{ .done = false };
            switch (ctx.jump) {
                .until_backtrack => {
                    if (!popped) {
                        rc.count -= 1;
                        st.pos = ctx.pos;
                    }
                    return .{ .done = popped };
                },
                .max_until2 => {
                    rc.last = @intCast(ctx.count);
                    if (popped) {
                        st.popDiscard();
                        return .{ .done = true };
                    }
                    st.pop();
                    rc.count -= 1;
                    st.pos = ctx.pos;
                    var c = child(ctx, ctx.code +| 1, .max_until3);
                    c.repeat = rc.prev;
                    return .{ .child = c };
                },
                .min_until2 => {
                    rc.last = @intCast(ctx.count);
                    if (!popped) {
                        rc.count -= 1;
                        st.pos = ctx.pos;
                    }
                    return .{ .done = popped };
                },
                else => {},
            }
            assert(ctx.jump == .max_until3 or ctx.jump == .min_until1);
            if (ctx.jump == .max_until3) {
                if (!popped) st.pos = ctx.pos;
                return .{ .done = popped };
            }
            return e.resumeMinUntil(ctx, popped);
        }

        fn resumeMinUntil(e: *Self, ctx: *Ctx, popped: bool) Err!Outcome {
            const st = e.st;
            assert(ctx.jump == .min_until1);
            if (popped) {
                st.popDiscard();
                return .{ .done = true };
            }
            if (ctx.count < 0) return .{ .done = false };
            ctx.repeat = @intCast(ctx.count);
            const rc = st.repeatAt(ctx.repeat) orelse return .{ .done = false };
            st.pos = ctx.pos;
            st.pop();
            if ((rc.count >= rc.max and rc.max != maxrepeat) or st.pos == rc.last) {
                rc.count -= 1;
                return .{ .done = false };
            }
            ctx.count = rc.last;
            rc.last = st.pos;
            return .{ .child = child(ctx, rc.code +| 4, .min_until2) };
        }

        fn resumeRepeatOne(e: *Self, ctx: *Ctx, popped: bool) Err!Outcome {
            const st = e.st;
            const min: i64 = e.peek(ctx, 2);
            switch (ctx.jump) {
                .repeat_one2 => {
                    if (popped) {
                        st.popDiscard();
                        return .{ .done = true };
                    }
                    if (ctx.count <= min) {
                        st.popDiscard();
                        return .{ .done = false };
                    }
                    ctx.pos -= 1;
                    ctx.count -= 1;
                    st.popKeep();
                    ctx.jump = .repeat_one1;
                    return .again;
                },
                .repeat_one1 => return e.repeatOneTail(ctx, min),
                .min_repeat_one1 => {
                    const max = e.peek(ctx, 3);
                    if (max == maxrepeat or ctx.count <= max) {
                        st.pos = ctx.pos;
                        return .{ .child = child(ctx, ctx.code +| e.peek(ctx, 1) +| 1, .min_repeat_one2) };
                    }
                    st.popDiscard();
                    return .{ .done = false };
                },
                else => {},
            }
            assert(ctx.jump == .min_repeat_one2);
            if (popped) {
                st.popDiscard();
                return .{ .done = true };
            }
            st.pos = ctx.pos;
            var cc = ctx.*;
            cc.code +|= 4;
            if (try e.count(&cc, 1) == 0) {
                st.popDiscard();
                return .{ .done = false };
            }
            ctx.pos += 1;
            ctx.count += 1;
            st.popKeep();
            ctx.jump = .min_repeat_one1;
            return .again;
        }

        /// REPEAT_ONE's backtracking step: when the tail starts with a literal, back off to
        /// a position where it can match, then try the tail.
        fn repeatOneTail(e: *Self, ctx: *Ctx, min: i64) Err!Outcome {
            const tail = ctx.code +| e.peek(ctx, 1) +| 1;
            if (e.req.code.at(tail) == op.literal) {
                const c = e.req.code.at(tail +| 1);
                const from = ctx.pos;
                while (e.atEnd(ctx.pos) or e.char(ctx.pos) != c) {
                    if (ctx.count <= min) {
                        e.st.popDiscard();
                        return .{ .done = false };
                    }
                    ctx.pos -= 1;
                    ctx.count -= 1;
                }
                try e.st.vm.charge((from - ctx.pos) / 32);
            }
            e.st.pos = ctx.pos;
            return .{ .child = child(ctx, tail, .repeat_one2) };
        }

        fn resumePossessive(e: *Self, ctx: *Ctx, popped: bool) Err!Outcome {
            const st = e.st;
            switch (ctx.jump) {
                .possessive1 => {
                    if (ctx.count < e.peek(ctx, 2)) {
                        var c = child(ctx, ctx.code +| 4, .possessive2);
                        c.toplevel = false;
                        return .{ .child = c };
                    }
                    ctx.pos = none_pos;
                    ctx.jump = .possessive3;
                    return .again;
                },
                .possessive2 => {
                    if (popped) {
                        ctx.pos = st.pos;
                        ctx.count += 1;
                        ctx.jump = .possessive1;
                        return .again;
                    }
                    st.pos = ctx.pos;
                    return .{ .done = false };
                },
                .possessive4 => {
                    if (popped) {
                        st.truncate(ctx.marks_base);
                        ctx.count += 1;
                        ctx.jump = .possessive3;
                        return .again;
                    }
                    st.restoreTo(ctx.marks_base);
                    st.pos = ctx.pos;
                    e.skipFrom(ctx, 1);
                    ctx.code +|= 1;
                    ctx.jump = .op;
                    return .dispatch;
                },
                else => {},
            }
            assert(ctx.jump == .possessive3);
            const max = e.peek(ctx, 3);
            if ((ctx.count < max or max == maxrepeat) and ctx.pos != st.pos) {
                ctx.marks_base = @intCast(st.frames.items.len);
                try st.push();
                ctx.pos = st.pos;
                var c = child(ctx, ctx.code +| 4, .possessive4);
                c.toplevel = false;
                return .{ .child = c };
            }
            ctx.pos = st.pos;
            e.skipFrom(ctx, 1);
            ctx.code +|= 1;
            ctx.jump = .op;
            return .dispatch;
        }

        /// Runs opcodes until one needs a sub-match or decides the frame.
        fn dispatch(e: *Self, ctx: *Ctx) Err!Outcome {
            assert(ctx.jump == .op);
            const st = e.st;
            var steps: u32 = 0;
            while (true) : (steps += 1) {
                if (steps & 63 == 63) try st.vm.charge(1);
                if (ctx.code >= e.req.code.words.len) return .{ .done = false };
                const k = e.peek(ctx, 0);
                switch (k) {
                    op.failure => return .{ .done = false },
                    op.success => {
                        if (!e.canSuccess(ctx)) return .{ .done = false };
                        st.pos = ctx.pos;
                        return .{ .done = true };
                    },
                    op.any,
                    op.any_all,
                    op.literal,
                    op.not_literal,
                    op.literal_ignore,
                    op.not_literal_ignore,
                    op.literal_uni_ignore,
                    op.not_literal_uni_ignore,
                    op.literal_loc_ignore,
                    op.not_literal_loc_ignore,
                    op.category,
                    op.in_,
                    op.in_ignore,
                    op.in_uni_ignore,
                    op.in_loc_ignore,
                    => {
                        if (e.atEnd(ctx.pos)) return .{ .done = false };
                        if (!e.matchOne(ctx.code, e.char(ctx.pos))) return .{ .done = false };
                        ctx.pos += 1;
                        switch (k) {
                            op.any, op.any_all => ctx.code += 1,
                            op.in_, op.in_ignore, op.in_uni_ignore, op.in_loc_ignore => e.skipFrom(ctx, 1),
                            else => ctx.code +|= 2,
                        }
                    },
                    op.at => {
                        if (!e.at(ctx.pos, e.peek(ctx, 1))) return .{ .done = false };
                        ctx.code +|= 2;
                    },
                    op.mark => {
                        st.setMark(e.peek(ctx, 1), ctx.pos);
                        ctx.code +|= 2;
                    },
                    op.info, op.jump => e.skipFrom(ctx, 1),
                    op.groupref, op.groupref_ignore, op.groupref_loc_ignore, op.groupref_uni_ignore => {
                        if (!try e.groupref(ctx, k)) return .{ .done = false };
                    },
                    op.groupref_exists => {
                        const span = st.markSpan(e.peek(ctx, 1));
                        if (span != null and span.?[0] <= span.?[1]) {
                            ctx.code +|= 3;
                        } else e.skipFrom(ctx, 2);
                    },
                    op.assert_not => {
                        if (ctx.pos < e.peek(ctx, 2)) {
                            e.skipFrom(ctx, 1);
                            continue;
                        }
                        return e.dispatchNested(ctx, k);
                    },
                    op.possessive_repeat_one => {
                        if (!try e.possessiveOne(ctx)) return .{ .done = false };
                    },
                    else => return e.dispatchNested(ctx, k),
                }
            }
        }

        /// The opcodes that start a sub-match or a backtracking loop.
        fn dispatchNested(e: *Self, ctx: *Ctx, k: u32) Err!Outcome {
            const st = e.st;
            switch (k) {
                op.assert_, op.assert_not => {
                    const back = e.peek(ctx, 2);
                    if (ctx.pos < back) return .{ .done = false };
                    if (k == op.assert_not) try st.push();
                    var c = child(ctx, ctx.code +| 3, if (k == op.assert_) .assert1 else .assert_not1);
                    c.toplevel = false;
                    c.pos -= back;
                    st.pos = c.pos;
                    return .{ .child = c };
                },
                op.branch => {
                    try st.push();
                    ctx.count = 1;
                    ctx.jump = .branch1;
                    return .again;
                },
                op.repeat => {
                    const id = try st.pushRepeat(.{
                        .count = -1,
                        .min = e.peek(ctx, 2),
                        .max = e.peek(ctx, 3),
                        .code = ctx.code,
                        .last = none_pos,
                        .prev = ctx.repeat,
                    });
                    st.pos = ctx.pos;
                    var c = child(ctx, ctx.code +| e.peek(ctx, 1) +| 1, .repeat1);
                    c.repeat = id;
                    return .{ .child = c };
                },
                op.max_until, op.min_until => return e.until(ctx, k),
                op.repeat_one, op.min_repeat_one => return e.repeatOne(ctx, k),
                op.atomic_group => {
                    st.pos = ctx.pos;
                    var c = child(ctx, ctx.code +| 2, .atomic1);
                    c.toplevel = false;
                    return .{ .child = c };
                },
                op.possessive_repeat => {
                    st.pos = ctx.pos;
                    ctx.count = 0;
                    ctx.jump = .possessive1;
                    return .again;
                },
                else => return .{ .done = false },
            }
        }

        /// MAX_UNTIL and MIN_UNTIL: the end of one iteration of a REPEAT.
        fn until(e: *Self, ctx: *Ctx, k: u32) Err!Outcome {
            const st = e.st;
            const rc = st.repeatAt(ctx.repeat) orelse return .{ .done = false };
            st.pos = ctx.pos;
            rc.count += 1;
            if (rc.count < rc.min) return .{ .child = child(ctx, rc.code +| 4, .until_backtrack) };
            if (k == op.max_until) {
                if ((rc.count < rc.max or rc.max == maxrepeat) and st.pos != rc.last) {
                    try st.push();
                    ctx.count = rc.last;
                    rc.last = st.pos;
                    return .{ .child = child(ctx, rc.code +| 4, .max_until2) };
                }
                rc.count -= 1;
                var c = child(ctx, ctx.code +| 1, .max_until3);
                c.repeat = rc.prev;
                return .{ .child = c };
            }
            assert(k == op.min_until);
            const prev = rc.prev;
            try st.push();
            ctx.count = ctx.repeat;
            var c = child(ctx, ctx.code +| 1, .min_until1);
            c.repeat = prev;
            return .{ .child = c };
        }

        /// REPEAT_ONE and MIN_REPEAT_ONE: a repeat of one single-character item.
        fn repeatOne(e: *Self, ctx: *Ctx, k: u32) Err!Outcome {
            const st = e.st;
            const min = e.peek(ctx, 2);
            if (e.remaining(ctx.pos) < min) return .{ .done = false };
            st.pos = ctx.pos;
            var n: u32 = 0;
            if (k == op.repeat_one or min > 0) {
                var cc = ctx.*;
                cc.code +|= 4;
                n = try e.count(&cc, if (k == op.repeat_one) e.peek(ctx, 3) else min);
                if (n < min) return .{ .done = false };
                ctx.pos = cc.pos;
            }
            if (e.req.code.at(ctx.code +| e.peek(ctx, 1) +| 1) == op.success and e.canSuccess(ctx)) {
                st.pos = ctx.pos;
                return .{ .done = true };
            }
            try st.push();
            ctx.count = n;
            ctx.jump = if (k == op.repeat_one) .repeat_one1 else .min_repeat_one1;
            return .again;
        }

        /// POSSESSIVE_REPEAT_ONE: as many items as match, with no backtracking.
        fn possessiveOne(e: *Self, ctx: *Ctx) Err!bool {
            const min = e.peek(ctx, 2);
            if (e.remaining(ctx.pos) < min) return false;
            e.st.pos = ctx.pos;
            var cc = ctx.*;
            cc.code +|= 4;
            const n = try e.count(&cc, e.peek(ctx, 3));
            if (n < min) return false;
            ctx.pos = cc.pos;
            e.skipFrom(ctx, 1);
            return true;
        }

        fn root(pos: u32) Ctx {
            return .{ .pos = pos, .code = 0, .toplevel = true, .repeat = no_repeat, .marks_base = 0 };
        }

        /// A match anchored at `req.start`, as `sre_lib.h` `SRE(match)` at the top level.
        pub fn match(e: *Self) Err!bool {
            e.st.reset(e.req.start);
            return e.run(root(e.req.start));
        }

        /// The first match at or after `req.start`, as `sre_lib.h` `SRE(search)`.
        pub fn search(e: *Self) Err!bool {
            const st = e.st;
            st.reset(e.req.start);
            var ctx = root(e.req.start);
            var end = e.req.end;
            if (e.req.code.at(0) == op.info) {
                const min = e.peek(&ctx, 3);
                if (e.remaining(ctx.pos) < min) return false;
                if (min > 1) end -= min - 1;
                const flags = e.peek(&ctx, 2);
                if (flags & info_prefix != 0) return e.searchLiteral(ctx, flags & info_literal != 0);
                if (flags & info_charset != 0) return e.searchCharset(ctx);
                e.skipFrom(&ctx, 1);
            }
            if (try e.run(ctx)) return true;
            if (e.req.code.at(ctx.code) == op.at) {
                const a = e.peek(&ctx, 1);
                if (a == at_code.beginning or a == at_code.beginning_string) return false;
            }
            e.req.must_advance = false;
            ctx.toplevel = false;
            while (e.req.start < end) {
                e.req.start += 1;
                st.reset(e.req.start);
                ctx.pos = e.req.start;
                if (try e.run(ctx)) return true;
            }
            return false;
        }

        /// Search for a pattern that starts with a known prefix:
        /// `<INFO> <skip> <flags> <min> <max> <len> <prefix skip> <prefix> <overlap>`.
        fn searchLiteral(e: *Self, start: Ctx, literal_only: bool) Err!bool {
            var ctx = start;
            const len = e.peek(&ctx, 5);
            const skip = e.peek(&ctx, 6);
            const prefix = ctx.code +| 7;
            const overlap = prefix +| len -| 1;
            if (len == 0) return false;
            e.skipFrom(&ctx, 1);
            ctx.code +|= 2 *| skip;
            e.req.must_advance = false;
            const k = e.req.code;
            const first = k.at(prefix);
            var scanned: u32 = 0;
            while (!e.atEnd(ctx.pos)) {
                while (e.char(ctx.pos) != first) {
                    ctx.pos += 1;
                    scanned += 1;
                    if (e.atEnd(ctx.pos)) return e.charged(scanned, false);
                }
                if (len == 1) {
                    if (try e.tryPrefix(ctx, ctx.pos, skip, literal_only)) return true;
                    ctx.pos += 1;
                    continue;
                }
                ctx.pos += 1;
                if (e.atEnd(ctx.pos)) return e.charged(scanned, false);
                var i: u32 = 1;
                while (true) {
                    scanned += 1;
                    if (e.char(ctx.pos) == k.at(prefix +| i)) {
                        i += 1;
                        if (i != len) {
                            ctx.pos += 1;
                            if (e.atEnd(ctx.pos)) return e.charged(scanned, false);
                            continue;
                        }
                        if (ctx.pos + 1 < len) break;
                        if (try e.tryPrefix(ctx, ctx.pos - (len - 1), skip, literal_only)) return true;
                        ctx.pos += 1;
                        if (e.atEnd(ctx.pos)) return e.charged(scanned, false);
                    }
                    // The overlap table falls back to a shorter prefix, so the loop ends.
                    const next = k.at(overlap +| i);
                    if (next == 0 or next >= i) break;
                    i = next;
                }
                if (scanned >= 1024) {
                    try e.st.vm.charge(scanned / 32);
                    scanned = 0;
                }
            }
            return e.charged(scanned, false);
        }

        fn charged(e: *const Self, scanned: u32, result: bool) Err!bool {
            try e.st.vm.charge(scanned / 32);
            return result;
        }

        /// A candidate start found by the prefix scan: the tail match after the prefix.
        fn tryPrefix(e: *Self, ctx: Ctx, at_pos: u32, skip: u32, literal_only: bool) Err!bool {
            assert(at_pos <= e.req.end);
            e.req.start = at_pos;
            e.st.reset(at_pos);
            e.st.pos = @min(at_pos +| skip, e.req.end);
            if (literal_only) return true;
            var next = ctx;
            next.pos = e.st.pos;
            return e.run(next);
        }

        /// Search for a pattern whose first character belongs to a set.
        fn searchCharset(e: *Self, start: Ctx) Err!bool {
            var ctx = start;
            const set = ctx.code +| 5;
            e.skipFrom(&ctx, 1);
            e.req.must_advance = false;
            while (true) {
                const from = ctx.pos;
                while (!e.atEnd(ctx.pos) and !e.req.code.charset(set, e.char(ctx.pos))) ctx.pos += 1;
                try e.st.vm.charge((ctx.pos - from) / 32);
                if (e.atEnd(ctx.pos)) return false;
                e.req.start = ctx.pos;
                e.st.reset(ctx.pos);
                if (try e.run(ctx)) return true;
                ctx.pos += 1;
            }
        }
    };
}
