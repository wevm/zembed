//! ECMAScript regular expressions for the engine in `src`: a compiler from a pattern of UTF-16
//! code units to a flat program, and a backtracking matcher that runs the program on a Latin-1 or
//! UTF-16 subject.
//!
//! The parser implements ECMAScript 2024 section 22.2 and the Annex B extensions.
//! It uses an explicit group stack. The matcher records changes on an undo trail.
//!
//! A program is plain bytes with no pointers, so a caller may copy it anywhere and run it later.
//! It is a 16-byte header (flags, group count, register count, code length, names length, and a
//! format tag), then the code, then one NUL-terminated UTF-8 name per group when any group has a
//! name. Every multi-byte field is little-endian and unaligned. Jumps are relative to the end of
//! their instruction, so the compiler moves blocks of code without patching them.
//!
//! Limits, each a SyntaxError: 255 nested groups ("stack overflow"), 254
//! capture groups ("too many captures"), 65534 ranges in one class ("too many ranges"), group
//! names of about 124 UTF-8 bytes (a 128-byte name buffer), and repetition counts
//! clamped to 2^31 - 1. The matcher allocates nothing: it keeps loop registers and backtrack
//! frames in the caller's `scratch`, returns `out_of_scratch` when that is full, and returns
//! `out_of_steps` when the caller's fuel ends. Each backtrack frame takes 16 bytes.
//!
//! Case-insensitive matching maps each character to the smallest code point of its partition.
//! The partitions in `fold_legacy` (toUpperCase-based, BMP code units) and `fold_unicode`
//! (simple case folding) cover all of Unicode. The tables follow Canonicalize.
//!
//! Property escapes `\p{...}` and `\P{...}` read the Unicode 17.0.0 tables of `unicode.zig`.
//! With the `v` flag, a class takes nested classes, intersection `&&`, subtraction `--`,
//! `\q{...}`, and properties of strings, on an explicit
//! stack. Strings match longest first, as alternatives before the code points. With `iv`, each
//! operand is folded to canonical forms before the set operations, and `\P` inverts after it
//! folds. A negated class rejects any operand that may hold strings (MayContainStrings).
//! Binary properties follow ECMA-262. In a lookbehind, a `\\q{...}` string matches backward,
//! so `/(?<=[\\q{ab}])c/v` finds `abc`. Group names take ID_Start and ID_Continue code
//! points under RegExpIdentifierName.
//!
//! Notes: with `iu`, `\W` excludes U+017F and U+212A as the spec
//! requires, and a forward `\k<name>` counts every group before the name. A start
//! inside a surrogate pair moves back to the pair with the `u` flag, the scan steps over pairs,
//! and `a{2,1` without `u` fails with "invalid repetition count".

const std = @import("std");
const unicode_props = @import("unicode.zig");
const assert = std.debug.assert;

/// The flags of a regular expression, in the bit order of `parseFlags`.
pub const Flags = packed struct(u8) {
    global: bool = false,
    ignore_case: bool = false,
    multiline: bool = false,
    dot_all: bool = false,
    unicode: bool = false,
    sticky: bool = false,
    has_indices: bool = false,
    unicode_sets: bool = false,
};

/// Parses a flags string such as "gi". Returns null for an unknown or repeated flag, and for
/// `u` together with `v`, which the spec rejects too.
pub fn parseFlags(text: []const u8) ?Flags {
    var bits: u8 = 0;
    for (text) |c| {
        const bit: u8 = switch (c) {
            'g' => 1,
            'i' => 2,
            'm' => 4,
            's' => 8,
            'u' => 16,
            'y' => 32,
            'd' => 64,
            'v' => 128,
            else => return null,
        };
        if (bits & bit != 0) return null;
        bits |= bit;
    }
    const flags: Flags = @bitCast(bits);
    if (flags.unicode and flags.unicode_sets) return null;
    assert(@as(u8, @bitCast(flags)) == bits);
    assert(@popCount(bits) <= text.len);
    return flags;
}

/// The errors of `compile`.
pub const CompileError = error{ OutOfMemory, Syntax };

/// Compiles a pattern (UTF-16 code units) to a program: plain bytes with no pointers, so the
/// caller can copy it into its heap arena and run it later from there. The caller owns the
/// returned slice and frees it with `gpa`. On error.Syntax, `message.*` holds the
/// SyntaxError text, a static string.
pub fn compile(
    gpa: std.mem.Allocator,
    pattern: []const u16,
    flags: Flags,
    message: *[]const u8,
) CompileError![]u8 {
    var parser: Parser = .{
        .gpa = gpa,
        .src = pattern,
        .flags = flags,
        .unicode = flags.unicode or flags.unicode_sets,
        .mode = initialMode(flags),
        .message = message,
        .stack = undefined,
    };
    defer parser.deinit();
    parser.total = parser.prescan(null, null);
    assert(parser.total >= 1);
    parser.stack[0] = .{ .kind = kind_top, .mode = parser.mode, .caps_before = 1 };
    parser.parse() catch |err| {
        if (err == error.OutOfMemory) message.* = "out of memory";
        return err;
    };
    assert(parser.depth == 1);
    assert(parser.captures <= max_captures);
    return parser.finish();
}

/// Returns the number of capture groups of a program, not counting group 0.
pub fn groupCount(program: []const u8) u32 {
    const header = Header.read(program);
    assert(header.groups >= 1);
    assert(header.groups <= max_captures);
    return header.groups - 1;
}

/// Returns the UTF-8 name of a named group, or null for an unnamed or unknown group. The
/// slice points into `program`.
pub fn groupName(program: []const u8, group: u32) ?[]const u8 {
    const header = Header.read(program);
    assert(header.groups >= 1);
    if (header.names_len == 0 or group == 0 or group >= header.groups) return null;
    const start = header_len + header.code_len;
    var names = NameIter{ .bytes = program[start..][0..header.names_len] };
    var index: u32 = 1;
    while (names.next()) |name| : (index += 1) {
        if (index == group) return if (name.len == 0) null else name;
    }
    assert(index <= header.groups);
    return null;
}

/// Returns the flags a program was compiled with.
pub fn flagsOf(program: []const u8) Flags {
    const header = Header.read(program);
    assert(header.groups >= 1);
    assert(header.code_len > 0);
    return header.flags;
}

/// The subject: Latin-1 bytes or UTF-16 units (the heap stores strings both ways).
pub const Input = union(enum) { narrow: []const u8, wide: []const u16 };

/// The outcome of `exec`.
pub const Result = enum { match, no_match, out_of_scratch, out_of_steps };

/// Runs `program` on `input` from code unit `start`. On match, captures[2*i] and
/// captures[2*i+1] hold group i's start and end, or -1 when it did not participate.
/// `captures.len` must be 2*(groupCount+1). `scratch` holds the loop registers and the
/// backtrack stack, and exec never allocates. `steps` drops by one per matcher step, and exec
/// returns out_of_steps when it reaches 0. With the sticky flag exec tries only `start`, and
/// otherwise it scans forward from `start`. The caller owns lastIndex.
pub fn exec(
    program: []const u8,
    input: Input,
    start: u32,
    captures: []i32,
    scratch: []u8,
    steps: *u64,
    lead: ?First,
) Result {
    const header = Header.read(program);
    assert(captures.len == 2 * @as(usize, header.groups));
    const unicode = header.flags.unicode or header.flags.unicode_sets;
    const subject = Subject.from(input, unicode);
    if (start > subject.len) return .no_match;
    const reg_bytes = @as(usize, header.regs) * 4;
    if (scratch.len < reg_bytes) return .out_of_scratch;
    const frame_room = (scratch.len - reg_bytes) / frame_size;
    var vm: Vm = .{
        .code = program[header_len..][0..header.code_len],
        .s = subject,
        .unicode = unicode,
        .caps = captures,
        .regs = scratch[0..reg_bytes],
        .frames = scratch[reg_bytes..],
        .room = @intCast(@min(frame_room, std.math.maxInt(u32))),
        .steps = steps,
    };
    var at = subject.alignStart(start);
    assert(at <= start);
    // On a Latin-1 subject, a position whose byte cannot start a match is skipped without an
    // attempt. Skip only positions where the first test must fail.
    if (lead != null) assert(!header.flags.sticky);
    const first: ?First = if (subject.is_wide) null else lead;
    while (true) {
        if (first) |f| {
            const bytes = subject.narrow;
            at = nextCandidate(f, bytes, at) orelse return .no_match;
            if (f.span) |span| {
                // The matcher spends a step on the repetition and one on the match.
                if (steps.* < 2) return .out_of_steps;
                const cap = at + @min(span.max, subject.len - at);
                var end = at;
                while (end < cap and f.set.isSet(bytes[end])) end += 1;
                if (end - at >= span.min) {
                    steps.* -= 2;
                    captures[0] = @intCast(at);
                    captures[1] = @intCast(end);
                    // A group repeated zero times has no code, so the program may still count it.
                    @memset(captures[2..], -1);
                    return .match;
                }
                steps.* -= 1;
                at += 1;
                continue;
            }
        } else if (@import("builtin").mode != .small and subject.is_wide and
            !subject.pairs and !header.flags.sticky)
        {
            at = vm.skipWide(at);
        }
        const matched = vm.attempt(at) catch |err| switch (err) {
            error.Scratch => return .out_of_scratch,
            error.Steps => return .out_of_steps,
        };
        if (matched) return .match;
        if (header.flags.sticky or at >= subject.len) return .no_match;
        at = subject.advance(at);
    }
}

// A word-start match cannot start after a word byte. A lead always consumes a character.
fn nextCandidate(first: First, bytes: []const u8, start: u32) ?u32 {
    var at = start;
    while (at < bytes.len) : (at += 1) {
        if (!first.set.isSet(bytes[at])) continue;
        if (first.word_start and at > 0 and isWord(bytes[at - 1], false)) continue;
        return at;
    }
    return null;
}

/// The Latin-1 bytes that can start a match.
const FirstSet = std.StaticBitSet(256);

/// What a match of `program` must start with on a Latin-1 subject, or null when `exec` must try
/// every position, as for a sticky expression. `exec` takes it from its caller, which computes
/// it once per program.
pub fn leadOf(program: []const u8) ?First {
    const header = Header.read(program);
    if (header.flags.sticky) return null;
    const code = program[header_len..][0..header.code_len];
    var f = firstSet(code) orelse return null;
    f.span = spanOf(code);
    return f;
}

/// The bounds of `code` when it is `op_star` of a greedy repetition at least once, its atom a
/// test `charSet` reads exactly, then `op_match`, or null for any other program.
fn spanOf(code: []const u8) ?Span {
    if (code.len <= len_star or code[0] != op_star or code[1] & 1 == 0) return null;
    const min = readU32(code, 2);
    const atom_len = readU32(code, 10);
    if (min == 0 or len_star + atom_len + 1 != code.len) return null;
    if (code[len_star + atom_len] != op_match) return null;
    if (code[len_star] != op_char and code[len_star] != op_class) return null;
    _ = charSet(code, len_star) orelse return null;
    const max = readU32(code, 6);
    assert(min <= max);
    return .{ .min = min, .max = max };
}

/// What a match must start with: a byte of `set`, and when `word_start` holds, no word byte
/// before it. The program then opens with `\b` and every byte of `set` is a word byte, so the
/// assertion holds only where the byte before is not one.
pub const First = struct { set: FirstSet, word_start: bool, span: ?Span = null };

/// The repetition bounds of a program that is one greedy repetition of a character test, as
/// `/\d+/`, whose match from a start is the run of bytes of `First.set` there, capped at `max`.
const Span = struct { min: u32, max: u32 };

/// The bytes a match of `code` can start with, or null when the program may match empty or
/// starts with something the walk does not follow. It steps over captures and zero-width
/// word and line-start assertions, which consume nothing, and reads the first character
/// test: a character, a class, or a repetition of one at least once. A case-insensitive,
/// backward, or inverted test gives up, so the set never leaves out a byte that can match.
fn firstSet(code: []const u8) ?First {
    var pc: u32 = 0;
    var boundary = false;
    // Each step moves `pc` forward, so the walk ends within the code.
    while (pc < code.len) {
        switch (code[pc]) {
            op_save => pc += 3,
            op_word => {
                boundary = boundary or code[pc + 1] & mode_invert == 0;
                pc += 2;
            },
            op_bol => pc += 2,
            op_star => {
                if (readU32(code, pc + 2) == 0) return null;
                return firstOf(charSet(code, pc + len_star) orelse return null, boundary);
            },
            op_char, op_class => return firstOf(charSet(code, pc) orelse return null, boundary),
            else => return null,
        }
    }
    return null;
}

/// `set` as a `First`, a word start when a `\b` came before it and `set` holds word bytes only.
fn firstOf(set: FirstSet, boundary: bool) First {
    var words = boundary;
    var it = set.iterator(.{});
    while (words) {
        const b = it.next() orelse break;
        words = isWord(@intCast(b), false);
    }
    if (words) assert(boundary);
    return .{ .set = set, .word_start = words };
}

/// The bytes the one-character test at `pc` accepts, or null for a mode the set ignores.
fn charSet(code: []const u8, pc: u32) ?FirstSet {
    var set: FirstSet = .empty;
    const mode = code[pc + 1];
    if (mode & (mode_icase | mode_backward | mode_invert) != 0) return null;
    switch (code[pc]) {
        op_char => {
            const c = readU32(code, pc + 2);
            if (c < 256) set.set(c);
        },
        op_class => {
            const count = readU16(code, pc + 2);
            for (0..count) |i| {
                const at: u32 = pc + 4 + @as(u32, @intCast(i)) * 8;
                const lo = readU32(code, at);
                const hi = readU32(code, at + 4);
                if (lo >= 256) continue;
                // `@min` with a comptime bound narrows to `u8`, so the end widens first.
                const last: u32 = @min(hi, 255);
                set.setRangeValue(.{ .start = lo, .end = last + 1 }, true);
            }
        },
        else => return null,
    }
    return set;
}

const header_len: u32 = 16;
const format_tag: u32 = 0x3165_7a72;
const max_captures: u32 = 255;
const max_depth: u32 = 256;
const max_code: u32 = 1 << 30;
const max_ranges: u32 = 65534;
const infinite: u32 = std.math.maxInt(i32);
const none: u32 = std.math.maxInt(u32);
const frame_size: usize = 16;

// Opcodes. Each comment shows the operand bytes after the opcode.
const op_match: u8 = 0; // None.
const op_char: u8 = 1; // Mode, u32 code point (canonical when the mode has icase).
const op_any: u8 = 2; // Mode.
const op_dot: u8 = 3; // Mode.
const op_class: u8 = 4; // Mode, u16 count, then count pairs of u32 low and high.
const op_bol: u8 = 5; // Mode.
const op_eol: u8 = 6; // Mode.
const op_word: u8 = 7; // Mode.
const op_save: u8 = 8; // U16 capture slot.
const op_reset: u8 = 9; // U8 first group, u8 last group.
const op_split_next: u8 = 10; // I32 offset of the alternative to try second.
const op_split_goto: u8 = 11; // I32 offset of the alternative to try first.
const op_goto: u8 = 12; // I32 offset.
const op_backref: u8 = 13; // Mode, u8 count, then count u8 groups.
const op_look: u8 = 14; // Mode, i32 offset past the matching op_look_end.
const op_look_end: u8 = 15; // None.
const op_loop_init: u8 = 16; // U16 register.
const op_loop_head: u8 = 17; // U16 register, u8 greedy, u32 min, u32 max, i32 exit offset.
const op_loop_pos: u8 = 18; // U16 register.
const op_loop_tail: u8 = 19; // U16 register, u8 empty check, u32 min, i32 head offset.
const op_star: u8 = 20; // U8 greedy, u32 min, u32 max, u32 atom length, then the atom.

// Mode bits of an instruction, and of the parser's current state.
const mode_backward: u8 = 1;
const mode_icase: u8 = 2;
const mode_invert: u8 = 4;
const mode_multiline: u8 = 8;
const mode_uword: u8 = 16;
const mode_dotall: u8 = 32;

/// A bit of an op_star's greedy byte: the characters it takes never need giving back, since
/// what follows ends the match or cannot start with a character the atom accepts. `star` then
/// pushes no frame because backtracking cannot change the result.
const star_keeps: u8 = 2;

const len_loop_head: u32 = 16;
const len_loop_tail: u32 = 12;
const len_star: u32 = 14;

fn initialMode(flags: Flags) u8 {
    var mode: u8 = 0;
    if (flags.ignore_case) mode |= mode_icase;
    if (flags.multiline) mode |= mode_multiline;
    if (flags.dot_all) mode |= mode_dotall;
    assert(mode & mode_backward == 0);
    assert(mode & mode_invert == 0);
    return mode;
}

fn readU16(bytes: []const u8, at: u32) u16 {
    assert(at + 2 <= bytes.len);
    assert(bytes.len <= std.math.maxInt(u32));
    return std.mem.readInt(u16, bytes[at..][0..2], .little);
}

fn readU32(bytes: []const u8, at: u32) u32 {
    assert(at + 4 <= bytes.len);
    assert(at < std.math.maxInt(u32));
    return std.mem.readInt(u32, bytes[at..][0..4], .little);
}

fn readI32(bytes: []const u8, at: u32) i32 {
    assert(at + 4 <= bytes.len);
    assert(at < std.math.maxInt(u32));
    return std.mem.readInt(i32, bytes[at..][0..4], .little);
}

/// Returns `end + offset`, the target of a relative jump.
fn target(end: u32, offset: i32) u32 {
    const value = @as(i64, end) + offset;
    assert(value >= 0);
    assert(value <= std.math.maxInt(u32));
    return @intCast(value);
}

const Header = struct {
    flags: Flags,
    groups: u32,
    regs: u32,
    code_len: u32,
    names_len: u32,

    fn read(program: []const u8) Header {
        assert(program.len >= header_len);
        assert(readU32(program, 12) == format_tag);
        const header: Header = .{
            .flags = @bitCast(program[0]),
            .groups = program[1],
            .regs = readU16(program, 2),
            .code_len = readU32(program, 4),
            .names_len = readU32(program, 8),
        };
        assert(header_len + @as(u64, header.code_len) + header.names_len == program.len);
        return header;
    }
};

/// Walks the names section: one NUL-terminated name per group, empty for an unnamed group.
const NameIter = struct {
    bytes: []const u8,
    at: u32 = 0,

    fn next(it: *NameIter) ?[]const u8 {
        assert(it.at <= it.bytes.len);
        if (it.at == it.bytes.len) return null;
        const rest = it.bytes[it.at..];
        const end = std.mem.indexOfScalar(u8, rest, 0) orelse rest.len;
        it.at += @intCast(@min(end + 1, rest.len));
        assert(it.at <= it.bytes.len);
        return rest[0..end];
    }
};

fn isDigit(c: u32) bool {
    return c >= '0' and c <= '9';
}

fn isOctal(c: u32) bool {
    return c >= '0' and c <= '7';
}

fn hexValue(c: u32) ?u32 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}

fn isHigh(c: u32) bool {
    return c >= 0xD800 and c <= 0xDBFF;
}

fn isLow(c: u32) bool {
    return c >= 0xDC00 and c <= 0xDFFF;
}

fn combine(high: u32, low: u32) u32 {
    assert(isHigh(high));
    assert(isLow(low));
    return 0x10000 + ((high - 0xD800) << 10) + (low - 0xDC00);
}

fn isLineTerminator(c: u32) bool {
    return c == '\n' or c == '\r' or c == 0x2028 or c == 0x2029;
}

/// Both a multiline anchor and a dot run stop at the first of four line terminators.
fn lineLength(units: []const u16) u32 {
    const V = @Vector(16, u16);
    var i: u32 = 0;
    while (units.len - i >= 16) : (i += 16) {
        const block: V = units[i..][0..16].*;
        const lf: u16 = @bitCast(block == @as(V, @splat('\n')));
        const cr: u16 = @bitCast(block == @as(V, @splat('\r')));
        const sep: u16 = @bitCast((block & @as(V, @splat(0xfffe))) == @as(V, @splat(0x2028)));
        if (lf | cr | sep != 0) return i + @ctz(lf | cr | sep);
    }
    while (i < units.len and !isLineTerminator(units[i])) i += 1;
    return i;
}

/// Reports whether `c` is a word character. With `uword` (the `iu` flags), it also accepts the
/// two characters that canonicalize to ASCII word characters: U+017F and U+212A.
fn isWord(c: u32, uword: bool) bool {
    if (c < 0x80) {
        return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or isDigit(c) or c == '_';
    }
    return uword and (c == 0x017F or c == 0x212A);
}

/// A run of the case tables: `len` code points from `start`, `step` apart, each mapping to the
/// code point `delta` away, the smallest member of its partition.
const Run = struct {
    start: u32,
    len: u32,
    step: u32,
    delta: i32,

    fn unpack(word: u64) Run {
        const run: Run = .{
            .start = @intCast(word & 0x1F_FFFF),
            .len = @intCast((word >> 21) & 0x7FF),
            .step = 1 + @as(u32, @intCast((word >> 32) & 1)),
            .delta = @as(i31, @bitCast(@as(u31, @truncate(word >> 33)))),
        };
        assert(run.len >= 1);
        assert(run.start + (run.len - 1) * run.step <= 0x10FFFF);
        return run;
    }

    fn last(run: Run) u32 {
        assert(run.len >= 1);
        if (run.step != 1) assert(run.step == 2);
        return run.start + (run.len - 1) * run.step;
    }
};

fn foldTable(unicode: bool) []const u64 {
    const table: []const u64 = if (unicode) &fold_unicode else &fold_legacy;
    assert(table.len > 0);
    assert(Run.unpack(table[0]).start >= 'a');
    return table;
}

/// Returns the canonical form of `c`: the smallest code point of its case partition. The
/// partitions are the spec's Canonicalize with simple case folding (`unicode`) or with
/// toUpperCase on BMP code units (otherwise).
fn canonicalize(c: u32, unicode: bool) u32 {
    if (c < 0x80) {
        if (c >= 'a' and c <= 'z') return c - 32;
        return c;
    }
    const table = foldTable(unicode);
    if (c > 0x10FFFF) assert(!unicode);
    var low: u32 = 0;
    var high: u32 = @intCast(table.len);
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (Run.unpack(table[mid]).start <= c) low = mid + 1 else high = mid;
    }
    assert(low <= table.len);
    if (low == 0) return c;
    const run = Run.unpack(table[low - 1]);
    assert(run.start <= c);
    if (c > run.last() or (c - run.start) % run.step != 0) return c;
    return target(c, run.delta);
}

const Range = [2]u32;
const RangeList = std.ArrayList(Range);

const digit_ranges = [_]Range{.{ '0', '9' }};
const space_ranges = [_]Range{
    .{ 0x09, 0x0D },     .{ 0x20, 0x20 },     .{ 0xA0, 0xA0 },     .{ 0x1680, 0x1680 },
    .{ 0x2000, 0x200A }, .{ 0x2028, 0x2029 }, .{ 0x202F, 0x202F }, .{ 0x205F, 0x205F },
    .{ 0x3000, 0x3000 }, .{ 0xFEFF, 0xFEFF },
};
const word_ranges = [_]Range{ .{ '0', '9' }, .{ 'A', 'Z' }, .{ '_', '_' }, .{ 'a', 'z' } };
const uword_ranges = word_ranges ++ [_]Range{ .{ 0x017F, 0x017F }, .{ 0x212A, 0x212A } };

/// Appends the ranges of `\d`, `\s`, or `\w` (lowercase `kind`) or of their complements.
fn appendBuiltin(
    gpa: std.mem.Allocator,
    list: *RangeList,
    kind: u8,
    uword: bool,
) error{OutOfMemory}!void {
    const base: []const Range = switch (kind | 0x20) {
        'd' => &digit_ranges,
        's' => &space_ranges,
        'w' => if (uword) &uword_ranges else &word_ranges,
        else => unreachable,
    };
    assert(base.len > 0);
    if (kind >= 'a') return list.appendSlice(gpa, base);
    var low: u32 = 0;
    for (base) |range| {
        assert(range[0] >= low);
        if (range[0] > low) try list.append(gpa, .{ low, range[0] - 1 });
        low = range[1] + 1;
    }
    if (low <= 0x10FFFF) try list.append(gpa, .{ low, 0x10FFFF });
}

fn rangeLess(_: void, a: Range, b: Range) bool {
    return a[0] < b[0];
}

/// Sorts the ranges and merges the ones that overlap or touch.
fn normalize(list: *RangeList) void {
    std.mem.sortUnstable(Range, list.items, {}, rangeLess);
    var out: usize = 0;
    for (list.items) |range| {
        assert(range[0] <= range[1]);
        if (out > 0 and range[0] <= list.items[out - 1][1] +| 1) {
            list.items[out - 1][1] = @max(list.items[out - 1][1], range[1]);
        } else {
            list.items[out] = range;
            out += 1;
        }
    }
    list.shrinkRetainingCapacity(out);
    assert(out <= list.capacity);
    assert(out == list.items.len);
}

/// Replaces sorted, merged ranges with their complement in 0 to 0x10FFFF.
fn invertRanges(gpa: std.mem.Allocator, list: *RangeList) error{OutOfMemory}!void {
    var out: RangeList = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, list.items.len + 1);
    var low: u32 = 0;
    for (list.items) |range| {
        assert(range[0] >= low);
        if (range[0] > low) out.appendAssumeCapacity(.{ low, range[0] - 1 });
        low = range[1] + 1;
    }
    if (low <= 0x10FFFF) out.appendAssumeCapacity(.{ low, 0x10FFFF });
    list.deinit(gpa);
    list.* = out;
    assert(list.items.len <= list.capacity);
}

/// Adds the canonical form of every member of every range, so a class tests the canonical
/// form of a character. Members outside the tables are their own canonical form.
fn canonicalizeRanges(
    gpa: std.mem.Allocator,
    list: *RangeList,
    unicode: bool,
) error{OutOfMemory}!void {
    const table = foldTable(unicode);
    const count = list.items.len;
    for (0..count) |index| {
        const range = list.items[index];
        assert(range[0] <= range[1]);
        for (table) |word| {
            const run = Run.unpack(word);
            const low = @max(range[0], run.start);
            const high = @min(range[1], run.last());
            if (low > high) continue;
            var c = low + (run.step - (low - run.start) % run.step) % run.step;
            while (c <= high) : (c += run.step) {
                const folded = target(c, run.delta);
                try list.append(gpa, .{ folded, folded });
            }
        }
    }
    assert(list.items.len >= count);
}

/// Appends the code points that are not their own canonical form, then sorts and merges.
fn appendNoncanonical(
    gpa: std.mem.Allocator,
    list: *RangeList,
    unicode: bool,
) error{OutOfMemory}!void {
    try list.append(gpa, .{ 'a', 'z' });
    for (foldTable(unicode)) |word| {
        const run = Run.unpack(word);
        assert(run.delta != 0);
        if (run.step == 1) {
            try list.append(gpa, .{ run.start, run.last() });
            continue;
        }
        var c = run.start;
        while (c <= run.last()) : (c += run.step) try list.append(gpa, .{ c, c });
    }
    normalize(list);
    assert(list.items.len > 0);
}

/// Replaces sorted, merged ranges with those of `list` less the members of `b`, also sorted
/// and merged.
fn subtractRanges(
    gpa: std.mem.Allocator,
    list: *RangeList,
    b: []const Range,
) error{OutOfMemory}!void {
    var out: RangeList = .empty;
    errdefer out.deinit(gpa);
    var j: usize = 0;
    for (list.items) |range| {
        var low = range[0];
        while (j < b.len and b[j][1] < low) j += 1;
        var k = j;
        while (k < b.len and b[k][0] <= range[1]) : (k += 1) {
            if (b[k][0] > low) try out.append(gpa, .{ low, b[k][0] - 1 });
            low = @max(low, b[k][1] +| 1);
        }
        if (low <= range[1]) try out.append(gpa, .{ low, range[1] });
    }
    list.deinit(gpa);
    list.* = out;
    assert(j <= b.len);
}

/// Replaces sorted, merged ranges with their members that `b`, also sorted and merged, holds.
fn intersectRanges(
    gpa: std.mem.Allocator,
    list: *RangeList,
    b: []const Range,
) error{OutOfMemory}!void {
    var out: RangeList = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    var j: usize = 0;
    while (i < list.items.len and j < b.len) {
        const low = @max(list.items[i][0], b[j][0]);
        const high = @min(list.items[i][1], b[j][1]);
        if (low <= high) try out.append(gpa, .{ low, high });
        if (list.items[i][1] < b[j][1]) i += 1 else j += 1;
    }
    list.deinit(gpa);
    list.* = out;
    assert(out.items.len <= out.capacity);
}

/// Replaces the ranges with the canonical forms of their members, sorted and merged: the
/// spec's MaybeSimpleCaseFolding, which the `v` flag applies to each operand of a class.
fn foldRanges(gpa: std.mem.Allocator, list: *RangeList) error{OutOfMemory}!void {
    try canonicalizeRanges(gpa, list, true);
    normalize(list);
    var other: RangeList = .empty;
    defer other.deinit(gpa);
    try appendNoncanonical(gpa, &other, true);
    try subtractRanges(gpa, list, other.items);
    if (list.items.len != 0) assert(list.items[list.items.len - 1][1] <= 0x10FFFF);
}

/// A class of the `v` flag: code points, and strings of other lengths sorted by `stringLess`
/// without duplicates. `may_strings` is the spec's MayContainStrings, which decides whether
/// the class may be negated.
const ClassSet = struct {
    ranges: RangeList = .empty,
    strings: std.ArrayList([]const u32) = .empty,
    may_strings: bool = false,
};

fn stringLess(_: void, a: []const u32, b: []const u32) bool {
    if (a.len != b.len) return a.len < b.len;
    return std.mem.order(u32, a, b) == .lt;
}

fn stringOrder(key: []const u32, item: []const u32) std.math.Order {
    if (key.len != item.len) return std.math.order(key.len, item.len);
    return std.mem.order(u32, key, item);
}

/// Sorts the strings and drops duplicates.
fn sortStrings(list: *std.ArrayList([]const u32)) void {
    std.mem.sortUnstable([]const u32, list.items, {}, stringLess);
    var out: usize = 0;
    for (list.items) |s| {
        if (out > 0 and std.mem.eql(u32, list.items[out - 1], s)) continue;
        list.items[out] = s;
        out += 1;
    }
    list.shrinkRetainingCapacity(out);
    assert(list.items.len == out);
}

fn hasString(sorted: []const []const u32, s: []const u32) bool {
    return std.sort.binarySearch([]const u32, sorted, s, stringOrder) != null;
}

/// Combines `y` into `x` by one class set operation: union (0), intersection (1), or
/// subtraction (2).
fn combineSets(
    gpa: std.mem.Allocator,
    x: *ClassSet,
    y: ClassSet,
    op: u8,
) error{OutOfMemory}!void {
    assert(op <= 2);
    switch (op) {
        0 => {
            try x.ranges.appendSlice(gpa, y.ranges.items);
            normalize(&x.ranges);
            try x.strings.appendSlice(gpa, y.strings.items);
            sortStrings(&x.strings);
            x.may_strings = x.may_strings or y.may_strings;
            return;
        },
        1 => try intersectRanges(gpa, &x.ranges, y.ranges.items),
        else => try subtractRanges(gpa, &x.ranges, y.ranges.items),
    }
    var out: usize = 0;
    for (x.strings.items) |s| {
        if (hasString(y.strings.items, s) != (op == 1)) continue;
        x.strings.items[out] = s;
        out += 1;
    }
    x.strings.shrinkRetainingCapacity(out);
    if (op == 1) x.may_strings = x.may_strings and y.may_strings;
    assert(x.strings.items.len == out);
}

/// A class being parsed with the `v` flag: its set so far, whether it is negated, its operation
/// (union 0, intersection 1, subtraction 2), and whether it has no operand yet.
const SetFrame = struct {
    set: ClassSet = .{},
    invert: bool = false,
    op: u8 = 0,
    first: bool = true,
};

const kind_top: u8 = 0;
const kind_group: u8 = 1;
const kind_capture: u8 = 2;
const kind_ahead: u8 = 3;
const kind_behind: u8 = 4;

const shape_assertion: u8 = 0;
const shape_simple: u8 = 1;
const shape_complex: u8 = 2;

const set_message = "invalid class set operation in regular expression";

/// One open group of the parser, or the whole pattern at the bottom of the stack.
const Frame = struct {
    kind: u8,
    /// The capture group number of a capturing group.
    group: u8 = 0,
    /// The parser's mode outside the group, restored when the group closes.
    mode: u8,
    /// Where the group's code starts, the start of the atom a quantifier wraps.
    atom_start: u32 = 0,
    /// Where the disjunction inside the group starts, where `|` inserts a split.
    disj_start: u32 = 0,
    /// Where the current alternative starts, where a lookbehind moves each new term.
    alt_start: u32 = 0,
    /// The goto that ends the previous alternative, patched at the next `|` or `)`.
    pending: u32 = none,
    /// The capture count before the group, the first group a quantifier resets.
    caps_before: u32,
    /// Where the op_look of a lookaround is.
    look_at: u32 = none,
};

/// A class atom: a character, or the builtin class `\d`, `\D`, `\s`, `\S`, `\w`, or `\W`.
const Atom = struct {
    c: u32 = 0,
    set: u8 = 0,
};

const Quant = struct {
    min: u32,
    max: u32,
    greedy: bool,
};

/// A group name in UTF-8, bounded by a 128-byte buffer.
const NameBuf = struct {
    bytes: [128]u8 = undefined,
    len: u32 = 0,

    fn slice(buf: *const NameBuf) []const u8 {
        assert(buf.len <= buf.bytes.len);
        assert(buf.len > 0);
        return buf.bytes[0..buf.len];
    }
};

fn unitAt(src: []const u16, index: u32) u32 {
    assert(src.len <= std.math.maxInt(u32));
    assert(index < none);
    if (index >= src.len) return none;
    return src[index];
}

/// Parses an escape after the backslash at `cursor.*`.
/// With `utf16`, it accepts `\u{...}`, joins an escaped surrogate pair, and refuses legacy
/// octal. Returns the value and moves the cursor, or returns `none` and leaves it.
fn escapeValue(src: []const u16, cursor: *u32, utf16: bool) u32 {
    var j = cursor.*;
    assert(j < src.len);
    const c = src[j];
    j += 1;
    const value: u32 = switch (c) {
        'b' => 8,
        'f' => 12,
        'n' => 10,
        'r' => 13,
        't' => 9,
        'v' => 11,
        'x' => blk: {
            const h0 = hexValue(unitAt(src, j)) orelse return none;
            const h1 = hexValue(unitAt(src, j + 1)) orelse return none;
            j += 2;
            break :blk h0 * 16 + h1;
        },
        'u' => blk: {
            const v = unicodeEscape(src, &j, utf16);
            if (v == none) return none;
            break :blk v;
        },
        '0'...'7' => blk: {
            var v: u32 = c - '0';
            if (utf16) {
                if (v != 0 or isDigit(unitAt(src, j))) return none;
                break :blk 0;
            }
            if (!isOctal(unitAt(src, j))) break :blk v;
            v = v * 8 + unitAt(src, j) - '0';
            j += 1;
            if (v >= 32 or !isOctal(unitAt(src, j))) break :blk v;
            v = v * 8 + unitAt(src, j) - '0';
            j += 1;
            break :blk v;
        },
        else => return none,
    };
    assert(j > cursor.*);
    cursor.* = j;
    return value;
}

/// Parses the digits of `\uHHHH` or `\u{H...}` at `cursor.*`, after the `u`.
fn unicodeEscape(src: []const u16, cursor: *u32, utf16: bool) u32 {
    var j = cursor.*;
    var value: u32 = 0;
    if (utf16 and unitAt(src, j) == '{') {
        j += 1;
        while (true) {
            const h = hexValue(unitAt(src, j)) orelse return none;
            j += 1;
            value = value * 16 + h;
            if (value > 0x10FFFF) return none;
            if (unitAt(src, j) == '}') break;
        }
        j += 1;
    } else {
        value = hex4(src, j) orelse return none;
        j += 4;
        if (utf16 and isHigh(value) and unitAt(src, j) == '\\' and unitAt(src, j + 1) == 'u') {
            if (hex4(src, j + 2)) |low| {
                if (isLow(low)) {
                    value = combine(value, low);
                    j += 6;
                }
            }
        }
    }
    assert(value <= 0x10FFFF);
    assert(j > cursor.*);
    cursor.* = j;
    return value;
}

fn hex4(src: []const u16, start: u32) ?u32 {
    assert(start < none - 4);
    var value: u32 = 0;
    for (0..4) |k| {
        const h = hexValue(unitAt(src, start + @as(u32, @intCast(k)))) orelse return null;
        value = value * 16 + h;
    }
    assert(value <= 0xFFFF);
    return value;
}

fn isSpace(c: u32) bool {
    for (space_ranges) |range| {
        if (c >= range[0] and c <= range[1]) return true;
    }
    return false;
}

/// Reports whether `c` may start (`first`) or continue a group name. Non-ASCII code points
/// pass unless they are surrogates or spaces, a superset of ID_Start and ID_Continue.
fn isNameChar(c: u32, first: bool) bool {
    if (c < 0x80) {
        const letter = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
        return letter or c == '$' or c == '_' or (!first and isDigit(c));
    }
    if (c == 0x200C or c == 0x200D) return !first;
    if (c > 0x10FFFF) return false;
    return unicode_props.has(if (first) "ID_Start" else "ID_Continue", c);
}

/// Parses a group name into `buf` after the `<`. On success the cursor moves past the `>`.
fn readName(src: []const u16, cursor: *u32, buf: *NameBuf) bool {
    var j = cursor.*;
    assert(j <= src.len);
    buf.len = 0;
    while (true) {
        var c = unitAt(src, j);
        if (c == '>') break;
        if (c == none) return false;
        j += 1;
        if (c == '\\') {
            if (unitAt(src, j) != 'u') return false;
            j += 1;
            c = unicodeEscape(src, &j, true);
            if (c == none) return false;
        } else if (isHigh(c) and isLow(unitAt(src, j))) {
            c = combine(c, unitAt(src, j));
            j += 1;
        }
        if (!isNameChar(c, buf.len == 0)) return false;
        if (buf.len + 4 + 1 > buf.bytes.len) return false;
        const n = std.unicode.utf8Encode(@intCast(c), buf.bytes[buf.len..]) catch return false;
        buf.len += n;
    }
    if (buf.len == 0) return false;
    assert(unitAt(src, j) == '>');
    cursor.* = j + 1;
    return true;
}

/// The compiler: one pass over the pattern that emits code, with an explicit stack of open
/// groups in place of recursion.
const Parser = struct {
    gpa: std.mem.Allocator,
    src: []const u16,
    i: u32 = 0,
    flags: Flags,
    unicode: bool,
    /// The current icase, multiline, dotall, and backward bits.
    mode: u8,
    code: std.ArrayList(u8) = .empty,
    /// One NUL-terminated name per capture group from 1, empty for an unnamed group.
    names: std.ArrayList(u8) = .empty,
    /// The alternative scope of each capture group from 1, for duplicate names.
    scopes: std.ArrayList(u8) = .empty,
    named: bool = false,
    captures: u32 = 1,
    /// The capture count of the whole pattern, from `prescan`.
    total: u32 = 1,
    /// Whether the pattern has a named group, from `prescan`.
    has_named: bool = false,
    scope: u8 = 0,
    regs: u32 = 0,
    depth: u32 = 1,
    stack: [max_depth]Frame,
    message: *[]const u8,
    /// The code points of the last `\p{...}`, `\P{...}`, or `\q{...}` atom (`Atom.set` 'p'
    /// or 'q'), inverted for `\P` without the `v` flag.
    prop: RangeList = .empty,
    /// The strings of that atom, each as its length and then its code points.
    prop_strings: std.ArrayList(u32) = .empty,
    /// Whether that atom was `\P` with the `v` flag, which inverts it after folding.
    prop_negated: bool = false,

    fn deinit(p: *Parser) void {
        assert(p.depth >= 1);
        assert(p.depth <= max_depth);
        p.code.deinit(p.gpa);
        p.names.deinit(p.gpa);
        p.scopes.deinit(p.gpa);
        p.prop.deinit(p.gpa);
        p.prop_strings.deinit(p.gpa);
    }

    fn fail(p: *Parser, text: []const u8) CompileError {
        assert(text.len > 0);
        assert(p.i <= p.src.len);
        p.message.* = text;
        return error.Syntax;
    }

    fn invalidEscape(p: *Parser) CompileError {
        assert(p.unicode);
        assert(p.i > 0);
        return p.fail("invalid escape sequence in regular expression");
    }

    fn peek(p: *const Parser, ahead: u32) u32 {
        assert(ahead <= 4);
        assert(p.i <= p.src.len);
        return unitAt(p.src, p.i + ahead);
    }

    fn len(p: *const Parser) u32 {
        assert(p.code.items.len <= max_code);
        assert(p.depth >= 1);
        return @intCast(p.code.items.len);
    }

    fn top(p: *Parser) *Frame {
        assert(p.depth >= 1);
        assert(p.depth <= max_depth);
        return &p.stack[p.depth - 1];
    }

    fn emit(p: *Parser, bytes: []const u8) CompileError!void {
        assert(bytes.len > 0);
        if (p.code.items.len + bytes.len > max_code) return error.OutOfMemory;
        try p.code.appendSlice(p.gpa, bytes);
        assert(p.code.items.len <= max_code);
    }

    fn insert(p: *Parser, where: u32, bytes: []const u8) CompileError!void {
        assert(where <= p.code.items.len);
        if (p.code.items.len + bytes.len > max_code) return error.OutOfMemory;
        try p.code.insertSlice(p.gpa, where, bytes);
        assert(p.code.items.len <= max_code);
    }

    fn emitOp(p: *Parser, op: u8, mode: u8) CompileError!void {
        assert(op <= op_star);
        assert(mode & mode_dotall == 0);
        try p.emit(&.{ op, mode });
    }

    /// Writes the relative offset at `field` of the instruction that ends at `end`.
    fn setJump(p: *Parser, field: u32, end: u32, dest: u32) void {
        assert(field + 4 <= end);
        assert(end <= p.code.items.len);
        const offset: i32 = @intCast(@as(i64, dest) - end);
        std.mem.writeInt(i32, p.code.items[field..][0..4], offset, .little);
    }

    /// Reads one pattern character, joining a surrogate pair with the `u` flag.
    fn readCp(p: *Parser) u32 {
        assert(p.i < p.src.len);
        const c: u32 = p.src[p.i];
        p.i += 1;
        if (p.unicode and isHigh(c) and isLow(p.peek(0))) {
            const low = p.peek(0);
            p.i += 1;
            return combine(c, low);
        }
        assert(c <= 0xFFFF);
        return c;
    }

    /// Parses decimal digits, clamping at 2^31 - 1.
    fn digits(p: *Parser) u32 {
        assert(isDigit(p.peek(0)));
        var value: u64 = 0;
        while (isDigit(p.peek(0))) : (p.i += 1) {
            value = @min(value * 10 + (p.peek(0) - '0'), infinite);
        }
        assert(value <= infinite);
        return @intCast(value);
    }

    fn finish(p: *Parser) CompileError![]u8 {
        try p.emit(&.{op_match});
        const names_len: u32 = if (p.named) @intCast(p.names.items.len) else 0;
        const code_len = p.len();
        const out = try p.gpa.alloc(u8, header_len + code_len + names_len);
        out[0] = @bitCast(p.flags);
        out[1] = @intCast(p.captures);
        std.mem.writeInt(u16, out[2..4], @intCast(p.regs), .little);
        std.mem.writeInt(u32, out[4..8], code_len, .little);
        std.mem.writeInt(u32, out[8..12], names_len, .little);
        std.mem.writeInt(u32, out[12..16], format_tag, .little);
        markKeeps(p.code.items);
        @memcpy(out[header_len..][0..code_len], p.code.items);
        @memcpy(out[header_len + code_len ..], p.names.items[0..names_len]);
        assert(Header.read(out).groups == p.captures);
        assert(p.regs <= 2 * max_depth);
        return out;
    }

    fn parse(p: *Parser) CompileError!void {
        assert(p.depth == 1);
        assert(p.i == 0);
        while (p.i < p.src.len) {
            switch (p.src[p.i]) {
                '|' => try p.alternate(),
                ')' => {
                    if (p.depth == 1) return p.fail("extraneous characters at the end");
                    try p.closeGroup();
                },
                '(' => try p.openGroup(),
                else => try p.term(),
            }
        }
        if (p.depth > 1) return p.fail("expecting ')'");
        p.patchPending(p.top());
        assert(p.i == p.src.len);
    }

    fn patchPending(p: *Parser, frame: *Frame) void {
        if (frame.pending == none) return;
        assert(p.code.items[frame.pending] == op_goto);
        assert(frame.pending + 5 <= p.len());
        p.setJump(frame.pending + 1, frame.pending + 5, p.len());
        frame.pending = none;
    }

    /// Ends an alternative: inserts a split before the disjunction so far, and emits a goto past
    /// the next alternative. The gotos chain to the end of the disjunction.
    fn alternate(p: *Parser) CompileError!void {
        assert(p.src[p.i] == '|');
        p.i += 1;
        const frame = p.top();
        p.patchPending(frame);
        assert(frame.pending == none);
        const body = p.len() - frame.disj_start;
        var split: [5]u8 = .{ op_split_next, 0, 0, 0, 0 };
        std.mem.writeInt(i32, split[1..5], @intCast(body + 5), .little);
        try p.insert(frame.disj_start, &split);
        frame.pending = p.len();
        try p.emit(&.{ op_goto, 0, 0, 0, 0 });
        frame.alt_start = p.len();
        if (p.has_named and p.scope == 255) return p.fail("too many named groups");
        p.scope +%= 1;
        assert(frame.alt_start == frame.pending + 5);
    }

    fn openGroup(p: *Parser) CompileError!void {
        assert(p.src[p.i] == '(');
        if (p.depth >= max_depth) return p.fail("stack overflow");
        var frame: Frame = .{
            .kind = kind_capture,
            .mode = p.mode,
            .atom_start = p.len(),
            .caps_before = p.captures,
        };
        if (p.peek(1) != '?') {
            p.i += 1;
            try p.names.append(p.gpa, 0);
            try p.scopes.append(p.gpa, p.scope);
            try p.openCapture(&frame);
        } else switch (p.peek(2)) {
            ':' => {
                p.i += 3;
                frame.kind = kind_group;
            },
            'i', 'm', 's', '-' => {
                p.i += 2;
                try p.modifiers();
                frame.kind = kind_group;
            },
            '=', '!' => try p.openLook(&frame, false, 3),
            '<' => switch (p.peek(3)) {
                '=', '!' => try p.openLook(&frame, true, 4),
                else => {
                    p.i += 3;
                    try p.defineName();
                    try p.openCapture(&frame);
                },
            },
            else => return p.fail("invalid group"),
        }
        frame.disj_start = p.len();
        frame.alt_start = frame.disj_start;
        assert(frame.disj_start >= frame.atom_start);
        p.stack[p.depth] = frame;
        p.depth += 1;
        assert(p.depth <= max_depth);
    }

    fn openCapture(p: *Parser, frame: *Frame) CompileError!void {
        if (p.captures >= max_captures) return p.fail("too many captures");
        assert(p.scopes.items.len == p.captures);
        assert(frame.atom_start == p.len());
        frame.kind = kind_capture;
        frame.group = @intCast(p.captures);
        p.captures += 1;
        try p.emitSave(frame.group, p.mode & mode_backward != 0);
    }

    fn emitSave(p: *Parser, group: u8, end: bool) CompileError!void {
        assert(group >= 1);
        assert(group < p.captures);
        const slot: u16 = @as(u16, group) * 2 + @intFromBool(end);
        var bytes: [3]u8 = .{ op_save, 0, 0 };
        std.mem.writeInt(u16, bytes[1..3], slot, .little);
        try p.emit(&bytes);
    }

    fn openLook(p: *Parser, frame: *Frame, behind: bool, skip: u32) CompileError!void {
        if (skip != 3) assert(skip == 4);
        const negative = p.peek(skip - 1) == '!';
        p.i += skip;
        frame.kind = if (behind) kind_behind else kind_ahead;
        frame.look_at = p.len();
        const mode: u8 = if (negative) mode_invert else 0;
        try p.emit(&.{ op_look, mode, 0, 0, 0, 0 });
        if (behind) p.mode |= mode_backward else p.mode &= ~mode_backward;
        assert(p.code.items[frame.look_at] == op_look);
    }

    /// Parses the flags of `(?ims-ims:` after the `(?`.
    fn modifiers(p: *Parser) CompileError!void {
        const add = try p.modifierMask();
        var remove: u8 = 0;
        if (p.peek(0) == '-') {
            p.i += 1;
            remove = try p.modifierMask();
        }
        if ((add == 0 and remove == 0) or add & remove != 0) {
            return p.fail("invalid modifiers");
        }
        if (p.peek(0) != ':') return p.fail("expecting ':'");
        p.i += 1;
        p.mode = (p.mode | add) & ~remove;
        assert(p.mode & add == add);
        assert(p.mode & remove == 0);
    }

    fn modifierMask(p: *Parser) CompileError!u8 {
        var mask: u8 = 0;
        while (true) : (p.i += 1) {
            const bit: u8 = switch (p.peek(0)) {
                'i' => mode_icase,
                'm' => mode_multiline,
                's' => mode_dotall,
                else => break,
            };
            if (mask & bit != 0) return p.fail(switch (bit) {
                mode_icase => "duplicate modifier: 'i'",
                mode_multiline => "duplicate modifier: 'm'",
                else => "duplicate modifier: 's'",
            });
            mask |= bit;
        }
        assert(mask & mode_backward == 0);
        assert(mask & mode_invert == 0);
        return mask;
    }

    fn closeGroup(p: *Parser) CompileError!void {
        assert(p.src[p.i] == ')');
        assert(p.depth > 1);
        p.i += 1;
        p.patchPending(p.top());
        p.depth -= 1;
        const frame = p.stack[p.depth];
        assert(frame.pending == none);
        switch (frame.kind) {
            kind_capture => try p.emitSave(frame.group, p.mode & mode_backward == 0),
            kind_ahead, kind_behind => {
                try p.emit(&.{op_look_end});
                p.setJump(frame.look_at + 2, frame.look_at + 6, p.len());
            },
            else => {},
        }
        p.mode = frame.mode;
        const ahead_atom = frame.kind == kind_ahead and !p.unicode;
        if (frame.kind <= kind_capture or ahead_atom) {
            try p.quantify(frame.atom_start, frame.caps_before, false);
        }
        p.finishTerm(frame.atom_start);
    }

    /// In a lookbehind, moves the term just emitted before the earlier terms of its
    /// alternative, so the code matches the terms from right to left.
    fn finishTerm(p: *Parser, term_start: u32) void {
        if (p.mode & mode_backward == 0) return;
        const frame = p.top();
        assert(term_start >= frame.alt_start);
        assert(term_start <= p.len());
        const items = p.code.items[frame.alt_start..];
        std.mem.rotate(u8, items, term_start - frame.alt_start);
    }

    fn term(p: *Parser) CompileError!void {
        const start = p.len();
        const caps = p.captures;
        const shape = try p.atom();
        assert(p.captures == caps);
        assert(shape <= shape_complex);
        if (shape != shape_assertion) try p.quantify(start, caps, shape == shape_simple);
        p.finishTerm(start);
    }

    fn atom(p: *Parser) CompileError!u8 {
        assert(p.i < p.src.len);
        assert(p.depth >= 1);
        const backward = p.mode & mode_backward;
        switch (p.src[p.i]) {
            '^' => {
                p.i += 1;
                try p.emitOp(op_bol, p.mode & mode_multiline);
                return shape_assertion;
            },
            '$' => {
                p.i += 1;
                try p.emitOp(op_eol, p.mode & mode_multiline);
                return shape_assertion;
            },
            '.' => {
                p.i += 1;
                try p.emitOp(if (p.mode & mode_dotall != 0) op_any else op_dot, backward);
                return shape_simple;
            },
            '*', '+', '?' => return p.fail("nothing to repeat"),
            '{' => {
                if (p.unicode) return p.fail("syntax error");
                if (p.braceIsQuantifier()) return p.fail("nothing to repeat");
            },
            '[' => {
                if (p.flags.unicode_sets) return p.classSet();
                try p.charClass();
                return shape_simple;
            },
            ']', '}' => if (p.unicode) return p.fail("syntax error"),
            '\\' => return p.escapeTerm(),
            else => {},
        }
        return p.literalAtom();
    }

    fn literalAtom(p: *Parser) CompileError!u8 {
        assert(p.i < p.src.len);
        const start = p.i;
        const a = try p.classAtom(false);
        assert(p.i > start);
        if (a.set == 'p' and p.flags.unicode_sets) {
            var arena: std.heap.ArenaAllocator = .init(p.gpa);
            defer arena.deinit();
            return p.emitSet(arena.allocator(), try p.atomSet(arena.allocator(), a));
        }
        try p.emitAtom(a);
        return shape_simple;
    }

    /// Reports whether a `{` in a term reads as a repetition count (Annex B).
    fn braceIsQuantifier(p: *const Parser) bool {
        assert(p.peek(0) == '{');
        if (!isDigit(p.peek(1))) return false;
        var j = p.i + 1;
        while (isDigit(unitAt(p.src, j))) j += 1;
        if (unitAt(p.src, j) == ',') {
            j += 1;
            while (isDigit(unitAt(p.src, j))) j += 1;
        }
        assert(j > p.i + 1);
        return unitAt(p.src, j) == '}';
    }

    fn escapeTerm(p: *Parser) CompileError!u8 {
        assert(p.peek(0) == '\\');
        assert(p.i + 1 <= p.src.len);
        switch (p.peek(1)) {
            'b', 'B' => {
                const invert: u8 = if (p.peek(1) == 'B') mode_invert else 0;
                const icase = p.mode & mode_icase != 0;
                const uword: u8 = if (p.unicode and icase) mode_uword else 0;
                p.i += 2;
                try p.emitOp(op_word, invert | uword);
                return shape_assertion;
            },
            'k' => return p.namedReference(),
            '0' => {
                p.i += 2;
                var c: u32 = 0;
                if (p.unicode) {
                    if (isDigit(p.peek(0))) {
                        return p.fail("invalid decimal escape in regular expression");
                    }
                } else if (isOctal(p.peek(0))) {
                    c = p.peek(0) - '0';
                    p.i += 1;
                    if (isOctal(p.peek(0))) {
                        c = c * 8 + p.peek(0) - '0';
                        p.i += 1;
                    }
                }
                try p.emitChar(c);
                return shape_simple;
            },
            '1'...'9' => return p.numberEscape(),
            else => return p.literalAtom(),
        }
    }

    fn numberEscape(p: *Parser) CompileError!u8 {
        p.i += 1;
        const first = p.i;
        assert(isDigit(p.peek(0)));
        const value = p.digits();
        if (value >= infinite or (value >= p.captures and value >= p.total)) {
            if (p.unicode) {
                return p.fail("back reference out of range in regular expression");
            }
            p.i = first;
            try p.emitChar(p.legacyOctal());
            return shape_simple;
        }
        assert(value < max_captures);
        assert(value >= 1);
        const group = [1]u8{@intCast(value)};
        try p.emitBackref(&group);
        return shape_complex;
    }

    /// Parses Annex B's legacy octal escape after a backslash, or a literal `8` or `9`.
    fn legacyOctal(p: *Parser) u32 {
        const d = p.peek(0);
        assert(isDigit(d));
        assert(d != '0');
        if (d > '7') {
            p.i += 1;
            return d;
        }
        var c: u32 = 0;
        if (d <= '3') {
            c = d - '0';
            p.i += 1;
        }
        if (isOctal(p.peek(0))) {
            c = c * 8 + p.peek(0) - '0';
            p.i += 1;
            if (isOctal(p.peek(0))) {
                c = c * 8 + p.peek(0) - '0';
                p.i += 1;
            }
        }
        return c;
    }

    fn namedReference(p: *Parser) CompileError!u8 {
        assert(p.peek(1) == 'k');
        const strict = p.unicode or p.has_named;
        const start = p.i;
        if (p.peek(2) != '<') {
            if (strict) return p.fail("expecting group name");
            return p.literalAtom();
        }
        var buf: NameBuf = .{};
        var cursor = p.i + 3;
        if (!readName(p.src, &cursor, &buf)) {
            if (strict) return p.fail("invalid group name");
            return p.literalAtom();
        }
        var found: [max_captures]u8 = undefined;
        var count = p.findDefined(&buf, &found);
        if (count == 0) count = p.prescan(&buf, &found);
        if (count == 0) {
            if (strict) return p.fail("group name not defined");
            return p.literalAtom();
        }
        assert(p.i == start);
        assert(cursor > start);
        p.i = cursor;
        try p.emitBackref(found[0..count]);
        return shape_complex;
    }

    /// Collects the groups defined so far whose name is `buf`.
    fn findDefined(p: *Parser, buf: *const NameBuf, found: *[max_captures]u8) u32 {
        var names = NameIter{ .bytes = p.names.items };
        var group: u32 = 1;
        var count: u32 = 0;
        while (names.next()) |name| : (group += 1) {
            if (!std.mem.eql(u8, name, buf.slice())) continue;
            found[count] = @intCast(group);
            count += 1;
        }
        assert(group == p.captures);
        assert(count < max_captures);
        return count;
    }

    /// Scans the whole pattern for groups. With no name,
    /// it returns the capture count including group 0 and sets `has_named`. With a name, it
    /// collects the groups of that name into `found` and returns how many.
    fn prescan(p: *Parser, want: ?*const NameBuf, found: ?*[max_captures]u8) u32 {
        const src = p.src;
        assert(src.len < none);
        assert((want == null) == (found == null));
        var group: u32 = 1;
        var count: u32 = 0;
        var j: u32 = 0;
        while (j < src.len and group < max_captures) : (j += 1) {
            switch (src[j]) {
                '(' => if (unitAt(src, j + 1) != '?') {
                    group += 1;
                } else if (unitAt(src, j + 2) == '<' and unitAt(src, j + 3) != '=' and
                    unitAt(src, j + 3) != '!')
                {
                    p.has_named = true;
                    if (want) |name| {
                        var buf: NameBuf = .{};
                        var cursor = j + 3;
                        const ok = readName(src, &cursor, &buf);
                        if (ok and std.mem.eql(u8, buf.slice(), name.slice())) {
                            found.?[count] = @intCast(group);
                            count += 1;
                        }
                    }
                    group += 1;
                },
                '\\' => j += 1,
                '[' => {
                    j += 1;
                    while (j < src.len and src[j] != ']') : (j += 1) {
                        if (src[j] == '\\') j += 1;
                    }
                },
                else => {},
            }
        }
        assert(group <= max_captures);
        return if (want == null) group else count;
    }

    fn defineName(p: *Parser) CompileError!void {
        var buf: NameBuf = .{};
        var cursor = p.i;
        if (!readName(p.src, &cursor, &buf)) return p.fail("invalid group name");
        p.i = cursor;
        assert(p.scopes.items.len + 1 == p.captures);
        var names = NameIter{ .bytes = p.names.items };
        var group: u32 = 0;
        while (names.next()) |name| : (group += 1) {
            const same_scope = p.scopes.items[group] == p.scope;
            if (same_scope and std.mem.eql(u8, name, buf.slice())) {
                return p.fail("duplicate group name");
            }
        }
        assert(group + 1 == p.captures);
        try p.names.appendSlice(p.gpa, buf.slice());
        try p.names.append(p.gpa, 0);
        try p.scopes.append(p.gpa, p.scope);
        p.named = true;
        p.has_named = true;
        assert(p.names.items.len > 0);
    }

    fn emitChar(p: *Parser, c: u32) CompileError!void {
        assert(c <= 0x10FFFF);
        var mode = p.mode & mode_backward;
        var value = c;
        if (p.mode & mode_icase != 0) {
            mode |= mode_icase;
            value = canonicalize(c, p.unicode);
        }
        var bytes: [6]u8 = .{ op_char, mode, 0, 0, 0, 0 };
        std.mem.writeInt(u32, bytes[2..6], value, .little);
        try p.emit(&bytes);
        assert(value <= 0x10FFFF);
    }

    fn emitBackref(p: *Parser, groups: []const u8) CompileError!void {
        assert(groups.len >= 1);
        assert(groups.len < max_captures);
        const mode = p.mode & (mode_backward | mode_icase);
        try p.emit(&.{ op_backref, mode, @intCast(groups.len) });
        try p.emit(groups);
    }

    fn emitAtom(p: *Parser, a: Atom) CompileError!void {
        if (a.set == 0) return p.emitChar(a.c);
        assert(a.c == 0);
        var list: RangeList = .empty;
        defer list.deinit(p.gpa);
        try p.addAtom(&list, a);
        try p.emitClass(&list, false);
        assert(p.len() > 0);
    }

    fn addAtom(p: *Parser, list: *RangeList, a: Atom) CompileError!void {
        if (a.set != 0) assert(a.c == 0);
        assert(a.c <= 0x10FFFF);
        if (a.set == 0) return list.append(p.gpa, .{ a.c, a.c });
        if (a.set == 'p') return list.appendSlice(p.gpa, p.prop.items);
        const uword = p.unicode and p.mode & mode_icase != 0;
        try appendBuiltin(p.gpa, list, a.set, uword);
    }

    fn emitClass(p: *Parser, list: *RangeList, inverted: bool) CompileError!void {
        var mode = p.mode & mode_backward;
        if (p.mode & mode_icase != 0) {
            mode |= mode_icase;
            try canonicalizeRanges(p.gpa, list, p.unicode);
        }
        normalize(list);
        if (inverted) try invertRanges(p.gpa, list);
        try p.writeClass(list.items, mode);
    }

    /// Emits a class of sorted, merged ranges as they are.
    fn writeClass(p: *Parser, ranges: []const Range, mode: u8) CompileError!void {
        if (ranges.len != 0) assert(ranges[ranges.len - 1][1] <= 0x10FFFF);
        assert(mode & ~(mode_backward | mode_icase) == 0);
        if (ranges.len > max_ranges) return p.fail("too many ranges");
        var head: [4]u8 = .{ op_class, mode, 0, 0 };
        std.mem.writeInt(u16, head[2..4], @intCast(ranges.len), .little);
        try p.emit(&head);
        for (ranges) |range| {
            var pair: [8]u8 = undefined;
            std.mem.writeInt(u32, pair[0..4], range[0], .little);
            std.mem.writeInt(u32, pair[4..8], range[1], .little);
            try p.emit(&pair);
        }
    }

    fn charClass(p: *Parser) CompileError!void {
        assert(p.peek(0) == '[');
        p.i += 1;
        var inverted = false;
        if (p.peek(0) == '^') {
            inverted = true;
            p.i += 1;
        }
        var list: RangeList = .empty;
        defer list.deinit(p.gpa);
        while (true) {
            if (p.i >= p.src.len) return p.fail("unexpected end");
            if (p.src[p.i] == ']') break;
            try p.classItem(&list);
        }
        p.i += 1;
        try p.emitClass(&list, inverted);
        assert(p.i <= p.src.len);
        assert(p.src[p.i - 1] == ']');
    }

    fn classItem(p: *Parser, list: *RangeList) CompileError!void {
        const first = try p.classAtom(true);
        assert(first.c <= 0x10FFFF);
        const dash = p.peek(0) == '-' and p.peek(1) != ']';
        if (!dash) return p.addAtom(list, first);
        if (first.set != 0) {
            if (p.unicode) return p.fail("invalid class range");
            return p.addAtom(list, first);
        }
        const dash_at = p.i;
        p.i += 1;
        const last = try p.classAtom(true);
        if (last.set != 0) {
            if (p.unicode) return p.fail("invalid class range");
            p.i = dash_at;
            return p.addAtom(list, first);
        }
        if (last.c < first.c) return p.fail("invalid class range");
        try list.append(p.gpa, .{ first.c, last.c });
        assert(p.i > dash_at);
    }

    /// Parses nested classes and set operations under `v` on an explicit stack, then emits
    /// the class and returns its shape.
    fn classSet(p: *Parser) CompileError!u8 {
        var arena_state: std.heap.ArenaAllocator = .init(p.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        var frames: std.ArrayList(SetFrame) = .empty;
        try p.openSet(a, &frames);
        while (true) {
            assert(frames.items.len >= 1);
            if (p.i >= p.src.len) return p.fail("unexpected end");
            const f = &frames.items[frames.items.len - 1];
            if (p.src[p.i] == ']') {
                p.i += 1;
                const done = try p.closeSet(a, f.*);
                frames.items.len -= 1;
                if (frames.items.len == 0) return p.emitSet(a, done);
                try p.addOperand(a, &frames.items[frames.items.len - 1], done);
                continue;
            }
            if (f.op != 0) try p.setOperator(f.op);
            if (p.i < p.src.len and p.src[p.i] == '[') {
                try p.openSet(a, &frames);
                continue;
            }
            const element = if (f.op == 0)
                try p.unionElement(a, f)
            else
                try p.atomSet(a, try p.classAtom(true));
            try p.addOperand(a, f, element);
        }
    }

    /// Adds an operand to a class by its operation. After the first operand, a `&&` or `--`
    /// makes the class an intersection or a subtraction.
    fn addOperand(p: *Parser, a: std.mem.Allocator, f: *SetFrame, x: ClassSet) CompileError!void {
        try combineSets(a, &f.set, x, f.op);
        if (!f.first) return;
        assert(f.op == 0);
        f.first = false;
        if (p.peek(0) == '&' and p.peek(1) == '&' and p.peek(2) != '&') {
            f.op = 1;
        } else if (p.peek(0) == '-' and p.peek(1) == '-') {
            f.op = 2;
        }
    }

    fn openSet(
        p: *Parser,
        a: std.mem.Allocator,
        frames: *std.ArrayList(SetFrame),
    ) CompileError!void {
        assert(p.src[p.i] == '[');
        if (frames.items.len == max_depth) return p.fail("stack overflow");
        p.i += 1;
        var frame: SetFrame = .{};
        if (p.peek(0) == '^') {
            frame.invert = true;
            p.i += 1;
        }
        try frames.append(a, frame);
        assert(frames.items.len <= max_depth);
    }

    /// Ends a class: negates it when it starts with `^`, which a class that may hold strings
    /// refuses.
    fn closeSet(p: *Parser, a: std.mem.Allocator, frame: SetFrame) CompileError!ClassSet {
        var set = frame.set;
        if (!frame.invert) return set;
        // The diagnostic buffer keeps 63 bytes, which
        // cuts the stray "debugger eval code" at the end of its format.
        if (set.may_strings) {
            return p.fail("negated character class with strings in regular expression debu");
        }
        assert(set.strings.items.len == 0);
        try invertRanges(a, &set.ranges);
        return set;
    }

    /// Consumes the `&&` or `--` before the next operand of an intersection or subtraction.
    fn setOperator(p: *Parser, op: u8) CompileError!void {
        if (op != 1) assert(op == 2);
        const ok = if (op == 1)
            p.peek(0) == '&' and p.peek(1) == '&' and p.peek(2) != '&'
        else
            p.peek(0) == '-' and p.peek(1) == '-';
        if (!ok) return p.fail("invalid operation in regular expression");
        p.i += 2;
    }

    /// Parses a character, a class escape, a property, a `\q{...}`, or a range in a union.
    fn unionElement(p: *Parser, a: std.mem.Allocator, f: *SetFrame) CompileError!ClassSet {
        const first = try p.classAtom(true);
        const dash = p.peek(0) == '-' and p.peek(1) != ']';
        // A first operand followed by `--` starts a subtraction.
        if (!dash or (p.peek(1) == '-' and f.first)) return p.atomSet(a, first);
        if (first.set != 0) return p.fail("invalid class range");
        p.i += 1;
        const last = try p.classAtom(true);
        if (last.set != 0) return p.fail("invalid class range");
        if (last.c < first.c) return p.fail("invalid class range");
        f.first = false;
        var set: ClassSet = .{};
        try set.ranges.append(a, .{ first.c, last.c });
        if (p.mode & mode_icase != 0) try foldRanges(a, &set.ranges);
        return set;
    }

    /// The set of one atom, folded with the `i` flag, as the spec's MaybeSimpleCaseFolding.
    fn atomSet(p: *Parser, a: std.mem.Allocator, item: Atom) CompileError!ClassSet {
        const icase = p.mode & mode_icase != 0;
        var set: ClassSet = .{};
        if (item.set == 0) {
            const c = if (icase) canonicalize(item.c, true) else item.c;
            try set.ranges.append(a, .{ c, c });
            return set;
        }
        if (item.set == 'p' or item.set == 'q') {
            try set.ranges.appendSlice(a, p.prop.items);
            try p.takeStrings(a, &set, icase);
            set.may_strings = if (item.set == 'p')
                p.prop_strings.items.len > 0
            else
                set.strings.items.len > 0;
        } else {
            try appendBuiltin(a, &set.ranges, item.set, icase);
        }
        if (icase) try foldRanges(a, &set.ranges);
        normalize(&set.ranges);
        // The engine folds `\P{...}` before it inverts with the `v` flag, so the complement
        // holds whole case partitions.
        if (item.set == 'p' and p.prop_negated) try invertRanges(a, &set.ranges);
        return set;
    }

    /// Moves the strings of the last property or `\q{...}` into `set`: those of one code point
    /// to its ranges, the others to its strings, each folded with `icase`.
    fn takeStrings(
        p: *Parser,
        a: std.mem.Allocator,
        set: *ClassSet,
        icase: bool,
    ) CompileError!void {
        const flat = p.prop_strings.items;
        var at: usize = 0;
        while (at < flat.len) {
            const count = flat[at];
            const units = flat[at + 1 ..][0..count];
            at += 1 + count;
            if (count == 1) {
                try set.ranges.append(a, .{ units[0], units[0] });
                continue;
            }
            const copy = try a.dupe(u32, units);
            if (icase) for (copy) |*c| {
                c.* = canonicalize(c.*, true);
            };
            try set.strings.append(a, copy);
        }
        assert(at == flat.len);
        sortStrings(&set.strings);
    }

    /// Emits a class of the `v` flag: its strings longest first, then its code points, then the
    /// empty string. Returns its shape.
    fn emitSet(p: *Parser, a: std.mem.Allocator, set: ClassSet) CompileError!u8 {
        var mode = p.mode & mode_backward;
        if (p.mode & mode_icase != 0) mode |= mode_icase;
        if (set.strings.items.len == 0) {
            try p.writeClass(set.ranges.items, mode);
            return shape_simple;
        }
        const has_empty = set.strings.items[0].len == 0;
        const strings = set.strings.items[@intFromBool(has_empty)..];
        var gotos: std.ArrayList(u32) = .empty;
        var i = strings.len;
        while (i > 0) {
            i -= 1;
            const last = i == 0 and set.ranges.items.len == 0 and !has_empty;
            const split = p.len();
            if (!last) try p.emit(&.{ op_split_next, 0, 0, 0, 0 });
            try p.emitString(strings[i]);
            if (last) continue;
            try gotos.append(a, p.len());
            try p.emit(&.{ op_goto, 0, 0, 0, 0 });
            p.setJump(split + 1, split + 5, p.len());
        }
        if (set.ranges.items.len > 0) {
            const split = p.len();
            if (has_empty) try p.emit(&.{ op_split_next, 0, 0, 0, 0 });
            try p.writeClass(set.ranges.items, mode);
            if (has_empty) p.setJump(split + 1, split + 5, p.len());
        }
        for (gotos.items) |at| p.setJump(at + 1, at + 5, p.len());
        return shape_complex;
    }

    /// Emits the characters of a string, last first when matching backward.
    fn emitString(p: *Parser, string: []const u32) CompileError!void {
        assert(string.len >= 2);
        const backward = p.mode & mode_backward != 0;
        for (0..string.len) |k| {
            try p.emitChar(string[if (backward) string.len - 1 - k else k]);
        }
    }

    /// Parses one character or builtin class, in a class or as a term.
    fn classAtom(p: *Parser, in_class: bool) CompileError!Atom {
        if (p.i >= p.src.len) return p.fail("unexpected end");
        assert(p.i < p.src.len);
        if (p.src[p.i] == '\\') return p.escapeAtom(in_class);
        return p.classChar(in_class);
    }

    /// Reads one unescaped pattern character, refusing the ones the `v` flag reserves in a
    /// class.
    fn classChar(p: *Parser, in_class: bool) CompileError!Atom {
        assert(p.i < p.src.len);
        const c = p.src[p.i];
        assert(c != '\\');
        if (in_class and p.flags.unicode_sets) {
            const doubled = std.mem.indexOfScalar(u8, "&!#$%*+,.:;<=>?@^`~", @truncate(c));
            if (c < 0x80 and doubled != null and p.peek(1) == c) return p.fail(set_message);
            if (c < 0x80 and std.mem.indexOfScalar(u8, "()[]{}/-|", @truncate(c)) != null) {
                return p.fail("invalid character in class in regular expression");
            }
        }
        const value = p.readCp();
        assert(value <= 0x10FFFF);
        return .{ .c = value };
    }

    fn escapeAtom(p: *Parser, in_class: bool) CompileError!Atom {
        assert(p.peek(0) == '\\');
        p.i += 1;
        if (p.i >= p.src.len) return p.fail("unexpected end");
        const c = p.src[p.i];
        switch (c) {
            'd', 'D', 's', 'S', 'w', 'W' => {
                p.i += 1;
                return .{ .set = @intCast(c) };
            },
            'p', 'P' => if (p.unicode) {
                p.i += 1;
                return p.property(c == 'P');
            },
            'q' => if (p.flags.unicode_sets and in_class) {
                p.i += 1;
                return p.classString();
            },
            else => {},
        }
        return p.plainEscape(in_class);
    }

    /// Reads an escape that stands for one character, from the character after the backslash.
    /// A class escape or a property here is an invalid escape with the `u` flag.
    fn plainEscape(p: *Parser, in_class: bool) CompileError!Atom {
        assert(p.src[p.i - 1] == '\\');
        const c = p.src[p.i];
        p.i += 1;
        switch (c) {
            'c' => return p.controlEscape(in_class),
            '-' => if (!in_class and p.unicode) return p.invalidEscape(),
            '&', '!', '#', '%', ',', ':', ';', '<', '=', '>', '@', '`', '~' => {
                if (p.unicode and (!in_class or !p.flags.unicode_sets)) {
                    return p.invalidEscape();
                }
            },
            '^', '$', '\\', '.', '*', '+', '?', '(', ')', '[', ']', '{', '}', '|', '/' => {},
            else => return p.otherEscape(),
        }
        assert(c < 0x80);
        return .{ .c = c };
    }

    fn otherEscape(p: *Parser) CompileError!Atom {
        p.i -= 1;
        assert(p.src[p.i - 1] == '\\');
        var cursor = p.i;
        const value = escapeValue(p.src, &cursor, p.unicode);
        if (value != none) {
            assert(cursor > p.i);
            p.i = cursor;
            return .{ .c = value };
        }
        if (p.unicode) return p.invalidEscape();
        return .{ .c = p.readCp() };
    }

    /// Parses the braces of `\\p{...}` or `\\P{...}` into `prop`.
    fn property(p: *Parser, negated: bool) CompileError!Atom {
        if (p.peek(0) != '{') return p.fail("expecting '{' after \\p");
        p.i += 1;
        var name: [64]u8 = undefined;
        var value: [64]u8 = undefined;
        const name_len = p.propertyWord(&name) orelse
            return p.fail("unknown unicode property name");
        var value_len: u32 = 0;
        if (p.peek(0) == '=') {
            p.i += 1;
            value_len = p.propertyWord(&value) orelse
                return p.fail("unknown unicode property value");
        }
        if (p.peek(0) != '}') return p.fail("expecting '}'");
        p.i += 1;
        p.prop.clearRetainingCapacity();
        p.prop_strings.clearRetainingCapacity();
        const strings: ?*std.ArrayList(u32) =
            if (p.flags.unicode_sets and !negated) &p.prop_strings else null;
        const key = name[0..name_len];
        unicode_props.lookup(p.gpa, &p.prop, strings, key, value[0..value_len]) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return p.fail(unicode_props.message(err));
        };
        normalize(&p.prop);
        p.prop_negated = negated and p.flags.unicode_sets;
        if (negated and !p.flags.unicode_sets) try invertRanges(p.gpa, &p.prop);
        return .{ .set = 'p' };
    }

    /// Reads letters, digits, and `_` into `buf`. Returns their count, or null when they do not
    /// fit the 64-byte buffer.
    fn propertyWord(p: *Parser, buf: *[64]u8) ?u32 {
        var n: u32 = 0;
        while (n < buf.len) {
            const c = p.peek(0);
            const lower = c | 0x20;
            const word = (lower >= 'a' and lower <= 'z') or isDigit(c) or c == '_';
            if (!word) return n;
            if (n == buf.len - 1) return null;
            buf[n] = @intCast(c);
            n += 1;
            p.i += 1;
        }
        unreachable;
    }

    /// Parses the braces of `\\q{...}` into `prop_strings`, one string per alternative.
    fn classString(p: *Parser) CompileError!Atom {
        if (p.peek(0) != '{') return p.fail("expecting '{' after \\q");
        p.i += 1;
        p.prop.clearRetainingCapacity();
        p.prop_strings.clearRetainingCapacity();
        p.prop_negated = false;
        while (true) {
            const at = p.prop_strings.items.len;
            try p.prop_strings.append(p.gpa, 0);
            while (p.peek(0) != '}' and p.peek(0) != '|') {
                if (p.i >= p.src.len) return p.fail("unexpected end");
                const a = if (p.src[p.i] != '\\') try p.classChar(true) else blk: {
                    p.i += 1;
                    if (p.i >= p.src.len) return p.fail("unexpected end");
                    break :blk try p.plainEscape(true);
                };
                assert(a.set == 0);
                try p.prop_strings.append(p.gpa, a.c);
                p.prop_strings.items[at] += 1;
            }
            const end = p.peek(0);
            p.i += 1;
            if (end == '}') break;
        }
        assert(p.prop_strings.items.len >= 1);
        return .{ .set = 'q' };
    }

    fn controlEscape(p: *Parser, in_class: bool) CompileError!Atom {
        assert(p.src[p.i - 1] == 'c');
        const n = p.peek(0);
        const letter = (n >= 'a' and n <= 'z') or (n >= 'A' and n <= 'Z');
        const annex_b = in_class and !p.unicode and (isDigit(n) or n == '_');
        if (letter or annex_b) {
            p.i += 1;
            return .{ .c = n & 0x1F };
        }
        if (p.unicode) return p.invalidEscape();
        p.i -= 1;
        assert(p.src[p.i - 1] == '\\');
        return .{ .c = '\\' };
    }

    /// Parses a quantifier after an atom at `atom_start` and wraps the atom's code in it.
    fn quantify(p: *Parser, atom_start: u32, caps_before: u32, simple: bool) CompileError!void {
        assert(atom_start <= p.len());
        assert(caps_before <= p.captures);
        const q = (try p.quantifier()) orelse return;
        if (q.max == 0) {
            p.code.shrinkRetainingCapacity(atom_start);
            return;
        }
        if (q.min == 1 and q.max == 1) return;
        if (simple) return p.wrapStar(atom_start, q);
        return p.wrapLoop(atom_start, caps_before, q);
    }

    fn quantifier(p: *Parser) CompileError!?Quant {
        var q: Quant = .{ .min = 0, .max = infinite, .greedy = true };
        switch (p.peek(0)) {
            '*' => p.i += 1,
            '+' => {
                p.i += 1;
                q.min = 1;
            },
            '?' => {
                p.i += 1;
                q.max = 1;
            },
            '{' => if (!try p.braces(&q)) return null,
            else => return null,
        }
        if (p.peek(0) == '?') {
            p.i += 1;
            q.greedy = false;
        }
        assert(q.min <= q.max);
        assert(q.max <= infinite);
        return q;
    }

    /// Parses `{n}`, `{n,}`, or `{n,m}`. Without the `u` flag, a `{` that does not form one
    /// is not a quantifier (Annex B), and the caller leaves it for the next term.
    fn braces(p: *Parser, q: *Quant) CompileError!bool {
        assert(p.peek(0) == '{');
        const start = p.i;
        if (!isDigit(p.peek(1))) {
            if (p.unicode) return p.fail("invalid repetition count");
            return false;
        }
        p.i += 1;
        q.min = p.digits();
        q.max = q.min;
        if (p.peek(0) == ',') {
            p.i += 1;
            q.max = infinite;
            if (isDigit(p.peek(0))) {
                q.max = p.digits();
                if (q.max < q.min) return p.fail("invalid repetition count");
            }
        }
        if (p.peek(0) != '}') {
            if (p.unicode) return p.fail("expecting '}'");
            p.i = start;
            return false;
        }
        p.i += 1;
        assert(p.i > start);
        return true;
    }

    /// Wraps an atom that always matches one character in op_star, which repeats it without
    /// a frame per iteration.
    fn wrapStar(p: *Parser, atom_start: u32, q: Quant) CompileError!void {
        const atom_len = p.len() - atom_start;
        assert(atom_len >= 2);
        assert(atomLen(p.code.items, atom_start) == atom_len);
        var head: [len_star]u8 = undefined;
        head[0] = op_star;
        head[1] = @intFromBool(q.greedy);
        std.mem.writeInt(u32, head[2..6], q.min, .little);
        std.mem.writeInt(u32, head[6..10], q.max, .little);
        std.mem.writeInt(u32, head[10..14], atom_len, .little);
        try p.insert(atom_start, &head);
        assert(p.len() == atom_start + len_star + atom_len);
    }

    /// Wraps an atom in a counted loop. Each iteration resets the atom's captures, and an
    /// iteration past `min` that matches the empty string fails, as the spec's RepeatMatcher
    /// requires. Loops share registers by nesting level, since the trail restores them.
    fn wrapLoop(p: *Parser, atom_start: u32, caps_before: u32, q: Quant) CompileError!void {
        const reg: u16 = @intCast(2 * (p.depth - 1));
        p.regs = @max(p.regs, @as(u32, reg) + 2);
        const check = q.max > q.min;
        var prefix: [3 + len_loop_head + 3 + 3]u8 = undefined;
        var n: u32 = 0;
        prefix[0] = op_loop_init;
        std.mem.writeInt(u16, prefix[1..3], reg, .little);
        prefix[3] = op_loop_head;
        std.mem.writeInt(u16, prefix[4..6], reg, .little);
        prefix[6] = @intFromBool(q.greedy);
        std.mem.writeInt(u32, prefix[7..11], q.min, .little);
        std.mem.writeInt(u32, prefix[11..15], q.max, .little);
        std.mem.writeInt(i32, prefix[15..19], 0, .little);
        n = 3 + len_loop_head;
        if (check) {
            prefix[n] = op_loop_pos;
            std.mem.writeInt(u16, prefix[n + 1 ..][0..2], reg + 1, .little);
            n += 3;
        }
        if (p.captures > caps_before) {
            prefix[n..][0..3].* = .{ op_reset, @intCast(caps_before), @intCast(p.captures - 1) };
            n += 3;
        }
        try p.insert(atom_start, prefix[0..n]);
        const head_at = atom_start + 3;
        var tail: [len_loop_tail]u8 = undefined;
        tail[0] = op_loop_tail;
        std.mem.writeInt(u16, tail[1..3], reg, .little);
        tail[3] = @intFromBool(check);
        std.mem.writeInt(u32, tail[4..8], q.min, .little);
        std.mem.writeInt(i32, tail[8..12], 0, .little);
        const tail_at = p.len();
        try p.emit(&tail);
        p.setJump(head_at + 12, head_at + len_loop_head, p.len());
        p.setJump(tail_at + 8, p.len(), head_at);
        assert(p.code.items[head_at] == op_loop_head);
        assert(p.regs <= 2 * max_depth);
    }
};

/// A character read from the subject and the position past it in the reading direction.
const Char = struct {
    c: u32,
    next: u32,
};

/// The subject string. With the `u` flag, a UTF-16 surrogate pair reads as one character.
const Subject = struct {
    narrow: []const u8 = &.{},
    wide: []const u16 = &.{},
    is_wide: bool,
    len: u32,
    pairs: bool,

    fn from(input: Input, unicode: bool) Subject {
        const subject: Subject = switch (input) {
            .narrow => |bytes| .{
                .narrow = bytes,
                .is_wide = false,
                .len = @intCast(bytes.len),
                .pairs = false,
            },
            .wide => |units| .{
                .wide = units,
                .is_wide = true,
                .len = @intCast(units.len),
                .pairs = unicode,
            },
        };
        if (subject.pairs) assert(subject.is_wide);
        assert(subject.len < none);
        return subject;
    }

    fn unit(s: *const Subject, index: u32) u32 {
        assert(index < s.len);
        assert(s.len < none);
        return if (s.is_wide) s.wide[index] else s.narrow[index];
    }

    /// Reads the character at `pos`, or returns `next == none` at the end.
    fn after(s: *const Subject, pos: u32) Char {
        assert(pos <= s.len);
        if (pos >= s.len) return .{ .c = 0, .next = none };
        const c = s.unit(pos);
        if (s.pairs and isHigh(c) and pos + 1 < s.len and isLow(s.unit(pos + 1))) {
            return .{ .c = combine(c, s.unit(pos + 1)), .next = pos + 2 };
        }
        assert(pos + 1 <= s.len);
        return .{ .c = c, .next = pos + 1 };
    }

    /// Reads the character that ends at `pos`, or returns `next == none` at the start.
    fn before(s: *const Subject, pos: u32) Char {
        assert(pos <= s.len);
        if (pos == 0) return .{ .c = 0, .next = none };
        const c = s.unit(pos - 1);
        if (s.pairs and isLow(c) and pos >= 2 and isHigh(s.unit(pos - 2))) {
            return .{ .c = combine(s.unit(pos - 2), c), .next = pos - 2 };
        }
        assert(pos >= 1);
        return .{ .c = c, .next = pos - 1 };
    }

    /// Moves a start inside a surrogate pair back to the pair.
    fn alignStart(s: *const Subject, start: u32) u32 {
        assert(start <= s.len);
        if (!s.pairs or start == 0 or start >= s.len) return start;
        if (isLow(s.unit(start)) and isHigh(s.unit(start - 1))) return start - 1;
        assert(start > 0);
        return start;
    }

    fn advance(s: *const Subject, pos: u32) u32 {
        assert(pos < s.len);
        const next = s.after(pos).next;
        assert(next > pos);
        return next;
    }

    /// Steps an op_star back by one character toward `bound`, where its repetition began.
    fn retreat(s: *const Subject, pos: u32, bound: u32, backward: bool) u32 {
        assert(pos != bound);
        if (backward) {
            assert(pos < bound);
            const pair = s.pairs and bound - pos >= 2 and isHigh(s.unit(pos)) and
                isLow(s.unit(pos + 1));
            return if (pair) pos + 2 else pos + 1;
        }
        assert(pos > bound);
        const pair = s.pairs and pos - bound >= 2 and isLow(s.unit(pos - 1)) and
            isHigh(s.unit(pos - 2));
        return if (pair) pos - 2 else pos - 1;
    }
};

// Tags of the backtrack frames in `scratch`.
const tag_choice: u8 = 1; // A: pc, b: position.
const tag_cap: u8 = 2; // A: capture slot, b: its old value.
const tag_reg: u8 = 3; // A: register, b: its old value.
const tag_marker: u8 = 4; // Aux: mode, a: pc after the lookaround, b: position, c: outer marker.
const tag_greedy: u8 = 5; // A: op_star pc, b: position, c: position after `min` matches.
const tag_lazy: u8 = 6; // A: op_star pc, b: position, c: count so far.

const flow_next: u8 = 0;
const flow_fail: u8 = 1;
const flow_match: u8 = 2;

const Stop = error{ Scratch, Steps };

const Record = struct {
    tag: u8,
    aux: u8 = 0,
    a: u32,
    b: u32,
    c: u32 = 0,
};

/// The length of the instruction at `pc`, an op_star with its atom.
fn instrLen(code: []const u8, pc: u32) u32 {
    assert(pc < code.len);
    return switch (code[pc]) {
        op_match, op_look_end => 1,
        op_char, op_any, op_dot, op_class => atomLen(code, pc),
        op_bol, op_eol, op_word => 2,
        op_save, op_reset, op_loop_init, op_loop_pos => 3,
        op_split_next, op_split_goto, op_goto => 5,
        op_backref => 3 + @as(u32, code[pc + 2]),
        op_look => 6,
        op_loop_head => len_loop_head,
        op_loop_tail => len_loop_tail,
        op_star => len_star + readU32(code, pc + 10),
        else => unreachable,
    };
}

/// Sets `star_keeps` on each greedy op_star that never needs to give a character back.
fn markKeeps(code: []u8) void {
    var pc: u32 = 0;
    // Each instruction has a length of at least 1, so the walk ends within the code.
    while (pc < code.len) {
        const len = instrLen(code, pc);
        assert(len > 0);
        if (code[pc] == op_star and code[pc + 1] != 0 and keeps(code, pc + len_star, pc + len)) {
            code[pc + 1] |= star_keeps;
        }
        pc += len;
    }
    assert(pc == code.len);
}

/// Whether the repetition of the atom at `atom` never gives back, with `next` the instruction
/// after it: the match ends there, or the next character test accepts nothing the atom does.
fn keeps(code: []const u8, atom: u32, next: u32) bool {
    var at = next;
    while (code[at] == op_save) at += 3;
    if (code[at] == op_match) return true;
    const plain = mode_icase | mode_backward | mode_invert;
    for ([_]u32{ atom, at }) |pc| {
        if (code[pc] != op_char and code[pc] != op_class) return false;
        if (code[pc + 1] & plain != 0) return false;
    }
    return disjoint(code, atom, at);
}

/// Whether the character tests at `a` and `b`, each a character or a class of sorted ranges,
/// share no code point.
fn disjoint(code: []const u8, a: u32, b: u32) bool {
    const Ranges = struct {
        code: []const u8,
        pc: u32,
        fn count(r: @This()) u32 {
            return if (r.code[r.pc] == op_char) 1 else readU16(r.code, r.pc + 2);
        }
        fn get(r: @This(), i: u32) [2]u32 {
            if (r.code[r.pc] == op_char) return @splat(readU32(r.code, r.pc + 2));
            const at = r.pc + 4 + i * 8;
            return .{ readU32(r.code, at), readU32(r.code, at + 4) };
        }
    };
    const x: Ranges = .{ .code = code, .pc = a };
    const y: Ranges = .{ .code = code, .pc = b };
    var i: u32 = 0;
    var j: u32 = 0;
    // Each step moves one side past a range, so the walk ends after both counts.
    while (i < x.count() and j < y.count()) {
        const p = x.get(i);
        const q = y.get(j);
        if (p[1] < q[0]) {
            i += 1;
        } else if (q[1] < p[0]) {
            j += 1;
        } else return false;
    }
    return true;
}

fn atomLen(code: []const u8, pc: u32) u32 {
    const op = code[pc];
    if (op != op_char and op != op_any and op != op_dot) assert(op == op_class);
    assert(pc + 2 <= code.len);
    return switch (op) {
        op_char => 6,
        op_class => 4 + 8 * @as(u32, readU16(code, pc + 2)),
        else => 2,
    };
}

/// Reports whether the class at `pc` holds `c`, by binary search over its sorted ranges.
fn classHas(code: []const u8, pc: u32, c: u32) bool {
    assert(code[pc] == op_class);
    const count: u32 = readU16(code, pc + 2);
    const base = pc + 4;
    assert(base + 8 * count <= code.len);
    var low: u32 = 0;
    var high: u32 = count;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (readU32(code, base + 8 * mid + 4) < c) low = mid + 1 else high = mid;
    }
    return low < count and readU32(code, base + 8 * low) <= c;
}

/// The matcher: a backtracking machine over the program, with a trail of undo records and
/// choice points in the caller's scratch.
const Vm = struct {
    code: []const u8,
    s: Subject,
    unicode: bool,
    caps: []i32,
    regs: []u8,
    frames: []u8,
    room: u32,
    steps: *u64,
    sp: u32 = 0,
    marker: u32 = none,
    pc: u32 = 0,
    pos: u32 = 0,

    /// Each failure at the first instruction costs one step. Bound the scan by fuel and
    /// leave the end position to `attempt`, where even a failed test still costs a step.
    fn skipWide(vm: *Vm, start: u32) u32 {
        assert(vm.s.is_wide);
        assert(!vm.s.pairs);
        const end: u32 = start + @as(u32, @intCast(@min(vm.steps.*, vm.s.len - start)));
        const units = vm.s.wide;
        var at = start;
        // Leading capture saves have no choice point to undo. Each rejected unit
        // spends one step per save and one for the first character class.
        var pc: u32 = 0;
        while (vm.code[pc] == op_save) pc += 3;
        if (vm.code[pc] == op_class and vm.code[pc + 1] == 0) {
            const cost = pc / 3 + 1;
            const stop = start + @as(u32, @intCast(@min(vm.steps.* / cost, vm.s.len - start)));
            const n = readU16(vm.code, pc + 2);
            if (n == 1 or n == 2) {
                const lo = readU32(vm.code, pc + 4);
                const hi = readU32(vm.code, pc + 8);
                const lo2 = if (n == 2) readU32(vm.code, pc + 12) else lo;
                const hi2 = if (n == 2) readU32(vm.code, pc + 16) else hi;
                while (at < stop) : (at += 1) {
                    const c: u32 = units[at];
                    if (c -% lo <= hi - lo or c -% lo2 <= hi2 - lo2) break;
                }
                vm.steps.* -= @as(u64, at - start) * cost;
            }
            return at;
        }
        if (vm.code[0] == op_char and vm.code[1] == 0) {
            const c: u16 = @truncate(readU32(vm.code, 2));
            const run = units[start..end];
            at += @intCast(std.mem.indexOfScalar(u16, run, c) orelse run.len);
        } else if (vm.code[0] == op_bol and at != 0) {
            if (vm.code[1] & mode_multiline == 0) at = end;
            at += lineLength(units[at - 1 .. end - 1]);
        }
        assert(at <= end);
        vm.steps.* -= at - start;
        return at;
    }

    fn attempt(vm: *Vm, start: u32) Stop!bool {
        assert(start <= vm.s.len);
        assert(vm.caps.len >= 2);
        @memset(vm.caps, -1);
        vm.caps[0] = @intCast(start);
        vm.sp = 0;
        vm.marker = none;
        vm.pc = 0;
        vm.pos = start;
        while (true) {
            try vm.fuel();
            switch (try vm.step()) {
                flow_next => {},
                flow_match => return true,
                else => if (!try vm.backtrack()) return false,
            }
        }
    }

    fn fuel(vm: *Vm) Stop!void {
        if (vm.steps.* == 0) return error.Steps;
        vm.steps.* -= 1;
        assert(vm.sp <= vm.room);
        assert(vm.pos <= vm.s.len);
    }

    fn push(vm: *Vm, record: Record) Stop!void {
        assert(record.tag >= tag_choice);
        assert(record.tag <= tag_lazy);
        if (vm.sp >= vm.room) return error.Scratch;
        vm.write(vm.sp, record);
        vm.sp += 1;
    }

    fn write(vm: *Vm, index: u32, record: Record) void {
        assert(index < vm.room);
        const bytes = vm.frames[@as(usize, index) * frame_size ..][0..frame_size];
        bytes[0] = record.tag;
        bytes[1] = record.aux;
        bytes[2] = 0;
        bytes[3] = 0;
        std.mem.writeInt(u32, bytes[4..8], record.a, .little);
        std.mem.writeInt(u32, bytes[8..12], record.b, .little);
        std.mem.writeInt(u32, bytes[12..16], record.c, .little);
        assert(bytes[0] == record.tag);
    }

    fn read(vm: *const Vm, index: u32) Record {
        assert(index < vm.room);
        const bytes = vm.frames[@as(usize, index) * frame_size ..][0..frame_size];
        const record: Record = .{
            .tag = bytes[0],
            .aux = bytes[1],
            .a = std.mem.readInt(u32, bytes[4..8], .little),
            .b = std.mem.readInt(u32, bytes[8..12], .little),
            .c = std.mem.readInt(u32, bytes[12..16], .little),
        };
        assert(record.tag >= tag_choice);
        assert(record.tag <= tag_lazy);
        return record;
    }

    fn reg(vm: *const Vm, index: u32) u32 {
        assert(index * 4 + 4 <= vm.regs.len);
        assert(vm.regs.len % 4 == 0);
        return std.mem.readInt(u32, vm.regs[index * 4 ..][0..4], .little);
    }

    fn setReg(vm: *Vm, index: u32, value: u32) Stop!void {
        assert(index * 4 + 4 <= vm.regs.len);
        if (vm.sp > 0) try vm.push(.{ .tag = tag_reg, .a = index, .b = vm.reg(index) });
        std.mem.writeInt(u32, vm.regs[index * 4 ..][0..4], value, .little);
        assert(vm.reg(index) == value);
    }

    /// Sets a capture slot. With no frame below, nothing can backtrack, so no undo is kept.
    fn setCap(vm: *Vm, slot: u32, value: i32) Stop!void {
        assert(slot < vm.caps.len);
        assert(slot >= 2);
        const old: u32 = @bitCast(vm.caps[slot]);
        if (vm.sp > 0) try vm.push(.{ .tag = tag_cap, .a = slot, .b = old });
        vm.caps[slot] = value;
    }

    fn undo(vm: *Vm, record: Record) void {
        if (record.tag != tag_cap) assert(record.tag == tag_reg);
        if (record.tag == tag_cap) {
            assert(record.a < vm.caps.len);
            vm.caps[record.a] = @bitCast(record.b);
        } else {
            std.mem.writeInt(u32, vm.regs[record.a * 4 ..][0..4], record.b, .little);
        }
    }

    fn step(vm: *Vm) Stop!u8 {
        const code = vm.code;
        const pc = vm.pc;
        assert(pc < code.len);
        assert(vm.pos <= vm.s.len);
        switch (code[pc]) {
            op_match => {
                vm.caps[1] = @intCast(vm.pos);
                return flow_match;
            },
            op_char, op_any, op_dot, op_class => {
                const next = vm.matchOne(pc, vm.pos);
                if (next == none) return flow_fail;
                vm.pos = next;
                vm.pc = pc + atomLen(code, pc);
            },
            op_bol, op_eol, op_word => {
                if (!vm.assertion(code[pc], code[pc + 1])) return flow_fail;
                vm.pc = pc + 2;
            },
            op_save => {
                try vm.setCap(readU16(code, pc + 1), @intCast(vm.pos));
                vm.pc = pc + 3;
            },
            op_reset => {
                try vm.reset(code[pc + 1], code[pc + 2]);
                vm.pc = pc + 3;
            },
            op_loop_init, op_loop_pos => {
                const value = if (code[pc] == op_loop_init) 0 else vm.pos;
                try vm.setReg(readU16(code, pc + 1), value);
                vm.pc = pc + 3;
            },
            op_split_next, op_split_goto, op_goto => try vm.jump(),
            op_backref => return vm.backref(),
            op_look => try vm.look(),
            op_look_end => return vm.lookEnd(),
            op_loop_head => try vm.loopHead(),
            op_loop_tail => return vm.loopTail(),
            op_star => return vm.star(),
            else => unreachable,
        }
        if (vm.pc == pc) assert(code[pc] == op_goto);
        return flow_next;
    }

    /// Matches the one-character atom at `pc` at `pos`, and returns the position past it in
    /// the atom's direction, or `none`.
    fn matchOne(vm: *const Vm, pc: u32, pos: u32) u32 {
        const code = vm.code;
        assert(pc + 2 <= code.len);
        const mode = code[pc + 1];
        const ch = if (mode & mode_backward != 0) vm.s.before(pos) else vm.s.after(pos);
        if (ch.next == none) return none;
        const c = if (mode & mode_icase != 0) canonicalize(ch.c, vm.unicode) else ch.c;
        const ok = switch (code[pc]) {
            op_any => true,
            op_dot => !isLineTerminator(ch.c),
            op_char => c == readU32(code, pc + 2),
            op_class => classHas(code, pc, c),
            else => unreachable,
        };
        assert(ch.next != pos);
        return if (ok) ch.next else none;
    }

    fn assertion(vm: *const Vm, op: u8, mode: u8) bool {
        const s = &vm.s;
        const pos = vm.pos;
        assert(pos <= s.len);
        const multiline = mode & mode_multiline != 0;
        assert(mode & mode_backward == 0);
        switch (op) {
            op_bol => return pos == 0 or (multiline and isLineTerminator(s.unit(pos - 1))),
            op_eol => return pos == s.len or (multiline and isLineTerminator(s.unit(pos))),
            op_word => {
                const uword = mode & mode_uword != 0;
                const left = pos > 0 and isWord(s.unit(pos - 1), uword);
                const right = pos < s.len and isWord(s.unit(pos), uword);
                return (left != right) != (mode & mode_invert != 0);
            },
            else => unreachable,
        }
    }

    fn reset(vm: *Vm, first: u8, last: u8) Stop!void {
        assert(first >= 1);
        assert(first <= last);
        var group: u32 = first;
        while (group <= last) : (group += 1) {
            if (vm.caps[2 * group] != -1) try vm.setCap(2 * group, -1);
            if (vm.caps[2 * group + 1] != -1) try vm.setCap(2 * group + 1, -1);
        }
    }

    fn jump(vm: *Vm) Stop!void {
        const pc = vm.pc;
        const next = pc + 5;
        const dest = target(next, readI32(vm.code, pc + 1));
        assert(dest <= vm.code.len);
        switch (vm.code[pc]) {
            op_split_next => {
                try vm.push(.{ .tag = tag_choice, .a = dest, .b = vm.pos });
                vm.pc = next;
            },
            op_split_goto => {
                try vm.push(.{ .tag = tag_choice, .a = next, .b = vm.pos });
                vm.pc = dest;
            },
            else => vm.pc = dest,
        }
        assert(vm.pc < vm.code.len);
    }

    fn backref(vm: *Vm) Stop!u8 {
        const code = vm.code;
        const pc = vm.pc;
        const mode = code[pc + 1];
        const count: u32 = code[pc + 2];
        assert(count >= 1);
        vm.pc = pc + 3 + count;
        var start: i32 = -1;
        var end: i32 = -1;
        for (code[pc + 3 ..][0..count]) |group| {
            const s0 = vm.caps[2 * @as(u32, group)];
            const e0 = vm.caps[2 * @as(u32, group) + 1];
            if (s0 < 0 or e0 < 0) continue;
            start = s0;
            end = e0;
            break;
        }
        if (start < 0 or end <= start) return flow_next;
        const from: u32 = @intCast(start);
        const width: u32 = @intCast(end - start);
        assert(from + width <= vm.s.len);
        const icase = mode & mode_icase != 0;
        if (mode & mode_backward != 0) {
            if (vm.pos < width or !vm.same(from, vm.pos - width, width, icase)) return flow_fail;
            vm.pos -= width;
        } else {
            if (vm.s.len - vm.pos < width or !vm.same(from, vm.pos, width, icase)) {
                return flow_fail;
            }
            vm.pos += width;
        }
        assert(vm.pos <= vm.s.len);
        return flow_next;
    }

    /// Compares two windows of `width` units, by canonical characters with `icase`.
    fn same(vm: *const Vm, a: u32, b: u32, width: u32, icase: bool) bool {
        assert(a + width <= vm.s.len);
        assert(b + width <= vm.s.len);
        // A Unicode backreference cannot consume only half of a surrogate pair.
        if (vm.s.alignStart(b) != b or vm.s.alignStart(b + width) != b + width) return false;
        var i: u32 = 0;
        while (i < width) {
            const ca = vm.charWithin(a + i, a + width);
            const cb = vm.charWithin(b + i, b + width);
            if (ca.next - (a + i) != cb.next - (b + i)) return false;
            if (ca.c != cb.c) {
                if (!icase) return false;
                if (canonicalize(ca.c, vm.unicode) != canonicalize(cb.c, vm.unicode)) {
                    return false;
                }
            }
            i = ca.next - a;
        }
        assert(i == width);
        return true;
    }

    fn charWithin(vm: *const Vm, pos: u32, end: u32) Char {
        assert(pos < end);
        const ch = vm.s.after(pos);
        assert(ch.next != none);
        if (ch.next <= end) return ch;
        return .{ .c = vm.s.unit(pos), .next = pos + 1 };
    }

    fn look(vm: *Vm) Stop!void {
        const pc = vm.pc;
        const end = target(pc + 6, readI32(vm.code, pc + 2));
        assert(vm.code[end - 1] == op_look_end);
        const marker: Record = .{
            .tag = tag_marker,
            .aux = vm.code[pc + 1],
            .a = end,
            .b = vm.pos,
            .c = vm.marker,
        };
        try vm.push(marker);
        vm.marker = vm.sp - 1;
        vm.pc = pc + 6;
        assert(vm.read(vm.marker).tag == tag_marker);
    }

    /// Ends a lookaround body that matched. A positive lookaround drops the body's choice
    /// points, since a lookaround is atomic, but keeps its undo records for its captures. A
    /// negative one undoes the body and fails.
    fn lookEnd(vm: *Vm) u8 {
        assert(vm.marker != none);
        const index = vm.marker;
        const marker = vm.read(index);
        assert(marker.tag == tag_marker);
        vm.marker = marker.c;
        if (marker.aux & mode_invert != 0) {
            while (vm.sp > index + 1) {
                vm.sp -= 1;
                const record = vm.read(vm.sp);
                if (record.tag == tag_cap or record.tag == tag_reg) vm.undo(record);
            }
            vm.sp = index;
            return flow_fail;
        }
        var out = index;
        var in = index + 1;
        while (in < vm.sp) : (in += 1) {
            const record = vm.read(in);
            if (record.tag != tag_cap and record.tag != tag_reg) continue;
            vm.write(out, record);
            out += 1;
        }
        assert(out <= vm.sp);
        vm.sp = out;
        vm.pos = marker.b;
        vm.pc = marker.a;
        return flow_next;
    }

    fn loopHead(vm: *Vm) Stop!void {
        const code = vm.code;
        const pc = vm.pc;
        assert(code[pc] == op_loop_head);
        const count = vm.reg(readU16(code, pc + 1));
        const min = readU32(code, pc + 4);
        const max = readU32(code, pc + 8);
        assert(min <= max);
        const body = pc + len_loop_head;
        const exit = target(body, readI32(code, pc + 12));
        assert(count <= max);
        if (count < min) {
            vm.pc = body;
        } else if (count >= max) {
            vm.pc = exit;
        } else if (code[pc + 3] != 0) {
            try vm.push(.{ .tag = tag_choice, .a = exit, .b = vm.pos });
            vm.pc = body;
        } else {
            try vm.push(.{ .tag = tag_choice, .a = body, .b = vm.pos });
            vm.pc = exit;
        }
    }

    fn loopTail(vm: *Vm) Stop!u8 {
        const code = vm.code;
        const pc = vm.pc;
        const index: u32 = readU16(code, pc + 1);
        const count = vm.reg(index);
        const head = target(pc + len_loop_tail, readI32(code, pc + 8));
        assert(code[head] == op_loop_head);
        const past_min = count >= readU32(code, pc + 4);
        if (code[pc + 3] != 0 and past_min and vm.pos == vm.reg(index + 1)) return flow_fail;
        try vm.setReg(index, count + 1);
        vm.pc = head;
        assert(count < infinite);
        return flow_next;
    }

    /// Hoist the atom test out of the repetition. The minimum locates the backtrack bound
    /// only if each character consumes one unit. A negated range usually leaves two ranges.
    fn scanRun(vm: *const Vm, pc: u32, limit: u32) ?u32 {
        const code = vm.code;
        if (@import("builtin").mode == .small or vm.s.pairs or
            code[pc + 1] & (mode_backward | mode_icase) != 0) return null;
        var pos = vm.pos;
        assert(pos <= vm.s.len);
        const end = pos + @min(limit, vm.s.len - pos);
        if (code[pc] == op_dot) {
            if (vm.s.is_wide) return pos + lineLength(vm.s.wide[pos..end]);
            while (pos < end and !isLineTerminator(vm.s.unit(pos))) pos += 1;
        } else if (code[pc] == op_class) {
            const ranges = readU16(code, pc + 2);
            if (ranges == 0 or ranges > 2) return null;
            const lo = readU32(code, pc + 4);
            const hi = readU32(code, pc + 8);
            if (ranges == 1) {
                while (pos < end and vm.s.unit(pos) -% lo <= hi - lo) pos += 1;
            } else {
                const lo2 = readU32(code, pc + 12);
                const hi2 = readU32(code, pc + 16);
                while (pos < end) : (pos += 1) {
                    const c = vm.s.unit(pos);
                    if (c -% lo > hi - lo and c -% lo2 > hi2 - lo2) break;
                }
            }
        } else return null;
        assert(pos <= end);
        return pos;
    }

    fn star(vm: *Vm) Stop!u8 {
        const code = vm.code;
        const pc = vm.pc;
        const min = readU32(code, pc + 2);
        const max = readU32(code, pc + 6);
        const atom_pc = pc + len_star;
        assert(min <= max);
        assert(atomLen(code, atom_pc) == readU32(code, pc + 10));
        var pos = vm.pos;
        var count: u32 = 0;
        var bound: u32 = undefined;
        const greedy = code[pc + 1] != 0;
        if (vm.scanRun(atom_pc, if (greedy) max else min)) |stop| {
            pos = stop;
            count = pos - vm.pos;
            if (count < min) return flow_fail;
            bound = vm.pos + min;
        } else {
            while (count < min) : (count += 1) {
                pos = vm.matchOne(atom_pc, pos);
                if (pos == none) return flow_fail;
            }
            bound = pos;
            if (greedy) {
                while (count < max) : (count += 1) {
                    const next = vm.matchOne(atom_pc, pos);
                    if (next == none) break;
                    pos = next;
                }
            }
        }
        if (greedy) {
            const keep = code[pc + 1] & star_keeps != 0;
            if (pos != bound and !keep)
                try vm.push(.{ .tag = tag_greedy, .a = pc, .b = pos, .c = bound });
        } else if (count < max) {
            try vm.push(.{ .tag = tag_lazy, .a = pc, .b = pos, .c = count });
        }
        assert(count >= min);
        assert(count <= max);
        vm.pos = pos;
        vm.pc = atom_pc + readU32(code, pc + 10);
        return flow_next;
    }

    /// Pops frames until a choice point resumes, undoing changes on the way. Returns false
    /// when no choice point is left.
    fn backtrack(vm: *Vm) Stop!bool {
        assert(vm.sp <= vm.room);
        while (vm.sp > 0) {
            try vm.fuel();
            vm.sp -= 1;
            const record = vm.read(vm.sp);
            switch (record.tag) {
                tag_cap, tag_reg => vm.undo(record),
                tag_choice => {
                    vm.pc = record.a;
                    vm.pos = record.b;
                    return true;
                },
                tag_marker => {
                    vm.marker = record.c;
                    if (record.aux & mode_invert == 0) continue;
                    vm.pc = record.a;
                    vm.pos = record.b;
                    return true;
                },
                tag_greedy => {
                    try vm.resumeGreedy(record);
                    return true;
                },
                else => if (try vm.resumeLazy(record)) return true,
            }
        }
        assert(vm.sp == 0);
        return false;
    }

    /// Gives back one character of a greedy op_star and continues after it.
    fn resumeGreedy(vm: *Vm, record: Record) Stop!void {
        assert(record.tag == tag_greedy);
        const atom_pc = record.a + len_star;
        const backward = vm.code[atom_pc + 1] & mode_backward != 0;
        const pos = vm.s.retreat(record.b, record.c, backward);
        if (pos != record.c) {
            try vm.push(.{ .tag = tag_greedy, .a = record.a, .b = pos, .c = record.c });
        }
        vm.pos = pos;
        vm.pc = atom_pc + readU32(vm.code, record.a + 10);
        assert(vm.code[record.a] == op_star);
    }

    /// Takes one more character into a lazy op_star and continues after it.
    fn resumeLazy(vm: *Vm, record: Record) Stop!bool {
        assert(record.tag == tag_lazy);
        const atom_pc = record.a + len_star;
        const next = vm.matchOne(atom_pc, record.b);
        if (next == none) return false;
        const count = record.c + 1;
        if (count < readU32(vm.code, record.a + 6)) {
            try vm.push(.{ .tag = tag_lazy, .a = record.a, .b = next, .c = count });
        }
        vm.pos = next;
        vm.pc = atom_pc + readU32(vm.code, record.a + 10);
        assert(vm.code[record.a] == op_star);
        return true;
    }
};

// The case table generator groups equivalent characters:
// for each code point it joins its toLowerCase and toUpperCase images and its NFKD twins, splits
// each set by RegExp tests with the `i` or `iu` flag, and maps each member to the smallest one.
// Packing: bits 0 to 20 hold the first code point, bits 21 to 31 the run length, bit 32 a step
// of two, and bits 33 to 63 the signed delta.
const fold_legacy = [_]u64{
    0xffffffc003400061, 0xffffffc002e000e0, 0xffffffc000e000f8, 0xffffffff03000101,
    0xffffffff00600133, 0xffffffff0100013a, 0xffffffff02e0014b, 0xffffff0e00200178,
    0xffffffff0060017a, 0xffffffff00400183, 0xfffffffe00200188, 0xfffffffe0020018c,
    0xfffffffe00200192, 0xfffffffe00200199, 0xffffffff006001a1, 0xfffffffe002001a8,
    0xfffffffe002001ad, 0xfffffffe002001b0, 0xffffffff004001b4, 0xfffffffe002001b9,
    0xfffffffe002001bd, 0xfffffffe002001c5, 0xfffffffc002001c6, 0xfffffffe002001c8,
    0xfffffffc002001c9, 0xfffffffe002001cb, 0xfffffffc002001cc, 0xffffffff010001ce,
    0xffffff62002001dd, 0xffffffff012001df, 0xfffffffe002001f2, 0xfffffffc002001f3,
    0xfffffffe002001f5, 0xffffff3e002001f6, 0xffffff90002001f7, 0xffffffff028001f9,
    0xfffffefc00200220, 0xffffffff01200223, 0xfffffffe0020023c, 0xfffffeba0020023d,
    0xfffffffe00200242, 0xfffffe7a00200243, 0xffffffff00a00247, 0xfffffe5c00200253,
    0xfffffe6400200254, 0xfffffe6600400256, 0xfffffe6c00200259, 0xfffffe6a0020025b,
    0xfffffe6600200260, 0xfffffe6200200263, 0xfffffe5e00200268, 0xfffffe5a00200269,
    0xfffffe5a0020026f, 0xfffffe5600200272, 0xfffffe5400200275, 0xfffffe4c00200280,
    0xfffffe4c00200283, 0xfffffe4c00200288, 0xffffff7600200289, 0xfffffe4e0040028a,
    0xffffff720020028c, 0xfffffe4a00200292, 0xffffffff00400371, 0xfffffffe00200377,
    0xffffff5800200399, 0xfffffa320020039c, 0xffffffb4002003ac, 0xffffffb6006003ad,
    0xffffffc0010003b1, 0xffffff18002003b9, 0xffffffc0004003ba, 0xfffff9f2002003bc,
    0xffffffc000a003bd, 0xffffffc2002003c2, 0xffffffc0012003c3, 0xffffff80002003cc,
    0xffffff82004003cd, 0xffffff84002003d0, 0xffffff8e002003d1, 0xffffffa2002003d5,
    0xffffff94002003d6, 0xfffffff0002003d7, 0xffffffff018003d9, 0xffffff54002003f0,
    0xffffff60002003f1, 0xffffff18002003f3, 0xffffff40002003f5, 0xfffffffe002003f8,
    0xfffffff2002003f9, 0xfffffffe002003fb, 0xfffffefc006003fd, 0xffffffc004000430,
    0xffffff6002000450, 0xffffffff02200461, 0xffffffff0360048b, 0xffffffff00e004c2,
    0xffffffe2002004cf, 0xffffffff060004d1, 0xffffffa004c00561, 0xfffffff000c013f8,
    0xffffcf2400201c80, 0xffffcf2600201c81, 0xffffcf3800201c82, 0xffffcf3c00401c83,
    0xffffcf3a00201c85, 0xffffcf4800201c86, 0xffffcfb600201c87, 0xfffffffe00201c8a,
    0xffffe88005601c90, 0xffffe88000601cbd, 0xffffffff09601e01, 0xffffff8a00201e9b,
    0xffffffff06001ea1, 0xfffffff001001f08, 0xfffffff000c01f18, 0xfffffff001001f28,
    0xfffffff001001f38, 0xfffffff000c01f48, 0xfffffff100801f59, 0xfffffff001001f68,
    0xfffffff000401fb8, 0xffffff6c00401fba, 0xffffc70e00201fbe, 0xffffff5400801fc8,
    0xfffffff000401fd8, 0xffffff3800401fda, 0xfffffff000401fe8, 0xffffff2000401fea,
    0xfffffff200201fec, 0xffffff0000401ff8, 0xffffff0400401ffa, 0xffffffc80020214e,
    0xffffffe002002170, 0xfffffffe00202184, 0xffffffcc034024d0, 0xffffffa006002c30,
    0xfffffffe00202c61, 0xffffac1200202c62, 0xffffe23400202c63, 0xffffac3200202c64,
    0xffffabaa00202c65, 0xffffabb000202c66, 0xffffffff00602c68, 0xffffabc800202c6d,
    0xffffac0600202c6e, 0xffffabc200202c6f, 0xffffabc400202c70, 0xfffffffe00202c73,
    0xfffffffe00202c76, 0xffffab8200402c7e, 0xffffffff06402c81, 0xffffffff00402cec,
    0xfffffffe00202cf3, 0xffffc74004c02d00, 0xffffc74000202d27, 0xffffc74000202d2d,
    0xffffffff00a0a641, 0xfffeec7c0020a64a, 0xfffeec7a0020a64b, 0xffffffff0220a64d,
    0xffffffff01c0a681, 0xffffffff00e0a723, 0xffffffff03e0a733, 0xffffffff0040a77a,
    0xfffeebf80020a77d, 0xffffffff00a0a77f, 0xfffffffe0020a78c, 0xfffeb5b00020a78d,
    0xffffffff0040a791, 0xffffffff0140a797, 0xfffeb5780020a7aa, 0xfffeb5620020a7ab,
    0xfffeb56a0020a7ac, 0xfffeb57e0020a7ad, 0xfffeb5780020a7ae, 0xfffeb5dc0020a7b0,
    0xfffeb5ac0020a7b1, 0xfffeb5d60020a7b2, 0xffffffff0100a7b5, 0xffffffa00020a7c4,
    0xfffeb57a0020a7c5, 0xfffeeb900020a7c6, 0xffffffff0040a7c8, 0xfffeb5320020a7cb,
    0xffffffff0100a7cd, 0xfffeb37e0020a7dc, 0xfffffffe0020a7f6, 0xfffff8c00020ab53,
    0xfffed0600a00ab70, 0xffffffc00340ff41,
};

const fold_unicode = [_]u64{
    0xffffffc003400061, 0xffffffc002e000e0, 0xffffffc000e000f8, 0xffffffff03000101,
    0xffffffff00600133, 0xffffffff0100013a, 0xffffffff02e0014b, 0xffffff0e00200178,
    0xffffffff0060017a, 0xfffffda80020017f, 0xffffffff00400183, 0xfffffffe00200188,
    0xfffffffe0020018c, 0xfffffffe00200192, 0xfffffffe00200199, 0xffffffff006001a1,
    0xfffffffe002001a8, 0xfffffffe002001ad, 0xfffffffe002001b0, 0xffffffff004001b4,
    0xfffffffe002001b9, 0xfffffffe002001bd, 0xfffffffe002001c5, 0xfffffffc002001c6,
    0xfffffffe002001c8, 0xfffffffc002001c9, 0xfffffffe002001cb, 0xfffffffc002001cc,
    0xffffffff010001ce, 0xffffff62002001dd, 0xffffffff012001df, 0xfffffffe002001f2,
    0xfffffffc002001f3, 0xfffffffe002001f5, 0xffffff3e002001f6, 0xffffff90002001f7,
    0xffffffff028001f9, 0xfffffefc00200220, 0xffffffff01200223, 0xfffffffe0020023c,
    0xfffffeba0020023d, 0xfffffffe00200242, 0xfffffe7a00200243, 0xffffffff00a00247,
    0xfffffe5c00200253, 0xfffffe6400200254, 0xfffffe6600400256, 0xfffffe6c00200259,
    0xfffffe6a0020025b, 0xfffffe6600200260, 0xfffffe6200200263, 0xfffffe5e00200268,
    0xfffffe5a00200269, 0xfffffe5a0020026f, 0xfffffe5600200272, 0xfffffe5400200275,
    0xfffffe4c00200280, 0xfffffe4c00200283, 0xfffffe4c00200288, 0xffffff7600200289,
    0xfffffe4e0040028a, 0xffffff720020028c, 0xfffffe4a00200292, 0xffffffff00400371,
    0xfffffffe00200377, 0xffffff5800200399, 0xfffffa320020039c, 0xffffffb4002003ac,
    0xffffffb6006003ad, 0xffffffc0010003b1, 0xffffff18002003b9, 0xffffffc0004003ba,
    0xfffff9f2002003bc, 0xffffffc000a003bd, 0xffffffc2002003c2, 0xffffffc0012003c3,
    0xffffff80002003cc, 0xffffff82004003cd, 0xffffff84002003d0, 0xffffff8e002003d1,
    0xffffffa2002003d5, 0xffffff94002003d6, 0xfffffff0002003d7, 0xffffffff018003d9,
    0xffffff54002003f0, 0xffffff60002003f1, 0xffffff18002003f3, 0xffffff48002003f4,
    0xffffff40002003f5, 0xfffffffe002003f8, 0xfffffff2002003f9, 0xfffffffe002003fb,
    0xfffffefc006003fd, 0xffffffc004000430, 0xffffff6002000450, 0xffffffff02200461,
    0xffffffff0360048b, 0xffffffff00e004c2, 0xffffffe2002004cf, 0xffffffff060004d1,
    0xffffffa004c00561, 0xfffffff000c013f8, 0xffffcf2400201c80, 0xffffcf2600201c81,
    0xffffcf3800201c82, 0xffffcf3c00401c83, 0xffffcf3a00201c85, 0xffffcf4800201c86,
    0xffffcfb600201c87, 0xfffffffe00201c8a, 0xffffe88005601c90, 0xffffe88000601cbd,
    0xffffffff09601e01, 0xffffff8a00201e9b, 0xffffc48200201e9e, 0xffffffff06001ea1,
    0xfffffff001001f08, 0xfffffff000c01f18, 0xfffffff001001f28, 0xfffffff001001f38,
    0xfffffff000c01f48, 0xfffffff100801f59, 0xfffffff001001f68, 0xfffffff001001f88,
    0xfffffff001001f98, 0xfffffff001001fa8, 0xfffffff000401fb8, 0xffffff6c00401fba,
    0xffffffee00201fbc, 0xffffc70e00201fbe, 0xffffff5400801fc8, 0xffffffee00201fcc,
    0xffffc77a00201fd3, 0xfffffff000401fd8, 0xffffff3800401fda, 0xffffc79a00201fe3,
    0xfffffff000401fe8, 0xffffff2000401fea, 0xfffffff200201fec, 0xffffff0000401ff8,
    0xffffff0400401ffa, 0xffffffee00201ffc, 0xffffc50600202126, 0xffffbe420020212a,
    0xffffbf340020212b, 0xffffffc80020214e, 0xffffffe002002170, 0xfffffffe00202184,
    0xffffffcc034024d0, 0xffffffa006002c30, 0xfffffffe00202c61, 0xffffac1200202c62,
    0xffffe23400202c63, 0xffffac3200202c64, 0xffffabaa00202c65, 0xffffabb000202c66,
    0xffffffff00602c68, 0xffffabc800202c6d, 0xffffac0600202c6e, 0xffffabc200202c6f,
    0xffffabc400202c70, 0xfffffffe00202c73, 0xfffffffe00202c76, 0xffffab8200402c7e,
    0xffffffff06402c81, 0xffffffff00402cec, 0xfffffffe00202cf3, 0xffffc74004c02d00,
    0xffffc74000202d27, 0xffffc74000202d2d, 0xffffffff00a0a641, 0xfffeec7c0020a64a,
    0xfffeec7a0020a64b, 0xffffffff0220a64d, 0xffffffff01c0a681, 0xffffffff00e0a723,
    0xffffffff03e0a733, 0xffffffff0040a77a, 0xfffeebf80020a77d, 0xffffffff00a0a77f,
    0xfffffffe0020a78c, 0xfffeb5b00020a78d, 0xffffffff0040a791, 0xffffffff0140a797,
    0xfffeb5780020a7aa, 0xfffeb5620020a7ab, 0xfffeb56a0020a7ac, 0xfffeb57e0020a7ad,
    0xfffeb5780020a7ae, 0xfffeb5dc0020a7b0, 0xfffeb5ac0020a7b1, 0xfffeb5d60020a7b2,
    0xffffffff0100a7b5, 0xffffffa00020a7c4, 0xfffeb57a0020a7c5, 0xfffeeb900020a7c6,
    0xffffffff0040a7c8, 0xfffeb5320020a7cb, 0xffffffff0100a7cd, 0xfffeb37e0020a7dc,
    0xfffffffe0020a7f6, 0xfffff8c00020ab53, 0xfffed0600a00ab70, 0xfffffffe0020fb06,
    0xffffffc00340ff41, 0xffffffb005010428, 0xffffffb0048104d8, 0xffffffb201610597,
    0xffffffb201e105a3, 0xffffffb200e105b3, 0xffffffb2004105bb, 0xffffff8006610cc0,
    0xffffffc002c10d70, 0xffffffc0040118c0, 0xffffffc004016e60, 0xffffffca03216ebb,
    0xffffffbc0441e922,
};
