//! Word expansion: braces, tilde, parameters, command substitution (already run),
//! arithmetic, field splitting, pathnames and quote removal. bash 5.3 Reference Manual,
//! section 3.5.
//!
//! An explicit stack of tasks replaces recursion: a word task scans raw text, and a `${...}`
//! or `$((...))` inside it pushes a task that expands its own operands into scratch builders
//! before it appends a result. Each byte carries flags: `quoted` bytes are literal for
//! patterns and splitting, and `split` bytes came from an unquoted expansion, which IFS
//! splits. Command substitutions run before expansion starts, so `${x:-$(cmd)}` runs `cmd`
//! even when `x` is set, where bash runs it only when needed.
/// A Wasm engine optimizes each hot function whole, so a dispatch loop keeps its arms out of line
/// there. Native builds inline them, which ran `arith` 7% faster.
const outline = if (@import("builtin").cpu.arch.isWasm()) .never_inline else .auto;
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const files = @import("files");
const syntax = @import("syntax.zig");
const vars = @import("vars.zig");
const glob = @import("glob.zig");
const interp = @import("interp.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Shell = interp.Shell;

/// Every failure a command can meet: expansion, redirection, the volume and assignment.
pub const Error = files.Error ||
    error{ OutOfMemory, Limit, Expansion, Fatal, Discard, Syntax, Redirect, Readonly, Bad };

pub const quoted: u8 = 1;
pub const split: u8 = 2;

/// One field in progress. `kept` marks a field that survives even when empty.
pub const Field = struct {
    bytes: std.ArrayList(u8) = .empty,
    flags: std.ArrayList(u8) = .empty,
    kept: bool = false,
    /// The offsets of quoted empty strings, ascending. Each acts as bash's CTLNUL: a
    /// character that splitting keeps in its field and quote removal then drops.
    marks: std.ArrayList(u32) = .empty,
};

pub const Builder = struct {
    fields: std.ArrayList(Field) = .empty,

    fn top(b: *Builder, a: Allocator) Error!*Field {
        assert(b.fields.items.len <= max_len);
        if (b.fields.items.len == 0) try b.fields.append(a, .{});
        assert(b.fields.items.len > 0);
        return &b.fields.items[b.fields.items.len - 1];
    }

    fn add(b: *Builder, a: Allocator, bytes: Bytes, flag: u8) Error!void {
        assert(bytes.len <= max_len);
        const f = try b.top(a);
        // A field's first text sizes its lists exactly: most fields, such as each element
        // of `"${a[@]}"`, take one piece, and scratch memory never shrinks.
        if (f.bytes.capacity == 0) try f.bytes.ensureTotalCapacityPrecise(a, bytes.len);
        if (f.flags.capacity == 0) try f.flags.ensureTotalCapacityPrecise(a, bytes.len);
        try f.bytes.appendSlice(a, bytes);
        try f.flags.appendNTimes(a, flag, bytes.len);
        assert(f.bytes.items.len == f.flags.items.len);
    }

    fn keep(b: *Builder, a: Allocator) Error!void {
        assert(b.fields.items.len <= max_len);
        const f = try b.top(a);
        f.kept = true;
        if (f.marks.capacity == 0) try f.marks.ensureTotalCapacityPrecise(a, 1);
        try f.marks.append(a, @intCast(f.bytes.items.len));
    }

    fn brk(b: *Builder, a: Allocator) Error!void {
        assert(b.fields.items.len <= max_len);
        _ = try b.top(a);
        try b.fields.append(a, .{});
        assert(b.fields.items.len >= 2);
    }

    /// Joins every field with a space, as a word expanded where no splitting happens.
    fn joined(b: *const Builder, a: Allocator) Error!Field {
        assert(b.fields.items.len <= max_len);
        if (b.fields.items.len == 1) return b.fields.items[0];
        assert(b.fields.items.len != 1);
        var out: Field = .{};
        for (b.fields.items, 0..) |f, k| {
            if (k > 0) {
                try out.bytes.append(a, ' ');
                try out.flags.append(a, quoted);
            }
            const base: u32 = @intCast(out.bytes.items.len);
            for (f.marks.items) |mark| try out.marks.append(a, base + mark);
            try out.bytes.appendSlice(a, f.bytes.items);
            try out.flags.appendSlice(a, f.flags.items);
            out.kept = out.kept or f.kept;
        }
        assert(out.bytes.items.len == out.flags.items.len);
        return out;
    }
};

pub const Mode = enum { fields, string, pattern, heredoc, arith };

/// A parameter's value: one scalar, or the elements of an array or the positional list.
pub const Val = struct {
    list: []const Bytes = &.{},
    set: bool = false,
    array: bool = false,
    star: bool = false,
    /// What an unquoted star form joins with when IFS is null: `${!a[*]}` and `${!p*}`
    /// stay one word there, unlike `$*`.
    null_join: ?Bytes = null,
};

const WordTask = struct {
    raw: Bytes,
    i: u32 = 0,
    dq: bool,
    base: bool,
    out: u32,
    assign: bool = false,
    heredoc: bool = false,
    /// A `"$@"` inside the open quotes expanded to nothing, so the quotes keep no field.
    at_empty: bool = false,
    /// The operand of an unquoted `${x-word}`, whose unquoted literal bytes IFS splits.
    operand: bool = false,
    /// Past the `=` of an argument that reads as an assignment, where a tilde expands.
    value_at: ?u32 = null,
};

const Spec = struct {
    length: bool = false,
    indirect: bool = false,
    name: Bytes,
    sub: ?Bytes = null,
    op: Bytes = "",
    arg: Bytes = "",
    arg2: ?Bytes = null,
    text: Bytes,
};

const ParamTask = struct {
    spec: Spec,
    phase: u8 = 0,
    out: u32,
    dq: bool,
    tmp: u32 = 0,
    tmp2: u32 = 0,
    val: Val = .{},
    key: ?Bytes = null,
};

const ArithTask = struct {
    text: Bytes,
    whole: Bytes,
    phase: u8 = 0,
    out: u32,
    dq: bool,
    tmp: u32 = 0,
};

const Task = union(enum) { word: WordTask, param: ParamTask, arith: ArithTask };

/// The most tasks in progress at once: nested `${...}` and `$((...))`.
const max_tasks = 256;

pub const Expander = struct {
    sh: *Shell,
    a: Allocator,
    subs: []const interp.Sub,
    builders: std.ArrayList(Builder) = .empty,
    tasks: std.ArrayList(Task) = .empty,
    mode: Mode = .fields,

    fn builder(e: *Expander) Error!u32 {
        assert(e.tasks.items.len <= max_tasks);
        try e.builders.append(e.a, .{});
        assert(e.builders.items.len > 0);
        return @intCast(e.builders.items.len - 1);
    }

    fn push(e: *Expander, t: Task) Error!void {
        assert(e.tasks.items.len <= max_tasks);
        if (e.tasks.items.len >= max_tasks) return error.Limit;
        assert(e.tasks.items.len < max_tasks);
        try e.tasks.append(e.a, t);
    }

    /// Expands `raw` into builder `out`, with every nested task, before it returns.
    fn run(e: *Expander, w: WordTask) Error!void {
        assert(e.tasks.items.len <= max_tasks);
        assert(e.builders.items.len <= max_len);
        const floor = e.tasks.items.len;
        try e.push(.{ .word = w });
        for (0..1 << 24) |_| {
            if (e.tasks.items.len == floor) return;
            assert(e.tasks.items.len != floor);
            const t = &e.tasks.items[e.tasks.items.len - 1];
            const index: u32 = @intCast(e.tasks.items.len - 1);
            switch (t.*) {
                .word => try @call(outline, stepWord, .{ e, index }),
                .param => try @call(outline, stepParam, .{ e, index }),
                .arith => try @call(outline, stepArith, .{ e, index }),
            }
        }
        return error.Limit;
    }
};

fn isSpecialParam(c: u8) bool {
    return switch (c) {
        '@', '*', '#', '?', '-', '$', '!', '0'...'9' => true,
        else => false,
    };
}

fn isNameStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn nameEnd(raw: Bytes, start: u32) u32 {
    assert(raw.len <= max_len);
    var j = start;
    while (j < raw.len and isNameChar(raw[j])) j += 1;
    assert(j <= raw.len);
    return j;
}

/// The flag of bytes an expansion produces in this context.
fn expFlag(e: *const Expander, dq: bool) u8 {
    assert(e.tasks.items.len <= max_tasks);
    assert(e.builders.items.len <= max_len);
    if (dq) return quoted;
    return if (e.mode == .fields) split else 0;
}

fn litFlag(dq: bool) u8 {
    return if (dq) quoted else 0;
}

fn wordAt(e: *Expander, index: u32) *WordTask {
    assert(index < e.tasks.items.len);
    assert(e.tasks.items[index] == .word);
    return &e.tasks.items[index].word;
}

fn stepWord(e: *Expander, index: u32) Error!void {
    assert(e.tasks.items.len <= max_tasks);
    assert(e.builders.items.len <= max_len);
    const bound = e.tasks.items[index].word.raw.len + 1;
    for (0..bound) |_| {
        const t = wordAt(e, index);
        if (t.i >= t.raw.len) {
            _ = e.tasks.pop();
            return;
        }
        if (try wordChar(e, index)) return;
    }
    return error.Limit;
}

fn bld(e: *Expander, index: u32) *Builder {
    assert(e.tasks.items.len <= max_tasks);
    assert(index < e.builders.items.len);
    return &e.builders.items[index];
}

/// Handles the construct at the word task's cursor. Returns true when it pushed a task.
fn wordChar(e: *Expander, index: u32) Error!bool {
    assert(e.tasks.items.len <= max_tasks);
    const t = wordAt(e, index);
    const raw = t.raw;
    const i = t.i;
    const dq = t.base or t.dq;
    assert(i < raw.len);
    if (t.heredoc) return heredocChar(e, index);
    switch (raw[i]) {
        '\'' => if (!dq) {
            const end = std.mem.findScalarPos(u8, raw, i + 1, '\'') orelse raw.len;
            try bld(e, t.out).add(e.a, raw[i + 1 .. end], quoted);
            try bld(e, t.out).keep(e.a);
            t.i = @intCast(@min(end + 1, raw.len));
            return false;
        },
        '"' => {
            if (t.dq and !t.at_empty) try bld(e, t.out).keep(e.a);
            t.dq = !t.dq;
            t.at_empty = false;
            t.i += 1;
            return false;
        },
        '\\' => return backslash(e, t, dq),
        '$' => return dollar(e, index),
        '`' => {
            const end = try syntax.skipOne(raw, i, dq);
            try emitSub(e, t.out, raw[i..end], dq);
            t.i = end;
            return false;
        },
        '~' => if (!dq and tildeStart(t)) return tilde(e, t),
        '<', '>' => if (!dq and i + 1 < raw.len and raw[i + 1] == '(') {
            const end = try syntax.balanced(raw, i + 1);
            try bld(e, t.out).add(e.a, findSub(e, raw[i..end]), quoted);
            t.i = end;
            return false;
        },
        else => {},
    }
    var j = i + 1;
    while (j < raw.len and !wordSpecial(raw[j], dq)) j += 1;
    assert(j <= raw.len);
    const flag: u8 = if (t.operand and !dq) split else litFlag(dq);
    try bld(e, t.out).add(e.a, raw[i..j], flag);
    t.i = j;
    return false;
}

fn wordSpecial(c: u8, dq: bool) bool {
    return switch (c) {
        '\\', '$', '`', '"' => true,
        '\'', '~', ':', '<', '>' => !dq,
        else => false,
    };
}

fn backslash(e: *Expander, t: *WordTask, dq: bool) Error!bool {
    const raw = t.raw;
    const i = t.i;
    assert(raw[i] == '\\');
    if (i + 1 >= raw.len) {
        try bld(e, t.out).add(e.a, "\\", litFlag(dq));
        t.i += 1;
        return false;
    }
    const n = raw[i + 1];
    t.i += 2;
    if (n == '\n') return false;
    // In the word of a double-quoted `${...}`, bash drops the backslash before `}`, and
    // inside nested double quotes before every character.
    const loose = t.base and (n == '}' or t.dq);
    if (dq and !loose and std.mem.findScalar(u8, "$`\"\\", n) == null) {
        try bld(e, t.out).add(e.a, "\\", quoted);
        t.i -= 1;
        return false;
    }
    try bld(e, t.out).add(e.a, raw[i + 1 .. i + 2], quoted);
    assert(t.i <= raw.len);
    return false;
}

fn tildeStart(t: *const WordTask) bool {
    if (t.i == 0) return true;
    assert(t.i != 0);
    if (t.value_at) |at| if (t.i == at) return true;
    return t.assign and t.raw[t.i - 1] == ':';
}

fn tilde(e: *Expander, t: *WordTask) Error!bool {
    const raw = t.raw;
    assert(raw[t.i] == '~');
    var j = t.i + 1;
    // bash's tilde_additional_suffixes end a prefix at a colon in any word.
    while (j < raw.len and raw[j] != '/' and raw[j] != ':') : (j += 1) {
        if (!isNameChar(raw[j]) and raw[j] != '+' and raw[j] != '-' and raw[j] != '.') {
            try bld(e, t.out).add(e.a, "~", 0);
            t.i += 1;
            return false;
        }
    }
    const user = raw[t.i + 1 .. j];
    assert(user.len <= raw.len);
    const dir: ?Bytes = blk: {
        if (user.len == 0) break :blk e.sh.scalar("HOME") orelse "/work/home";
        if (std.mem.eql(u8, user, "+")) break :blk e.sh.scalar("PWD");
        if (std.mem.eql(u8, user, "-")) break :blk e.sh.scalar("OLDPWD");
        if (std.mem.eql(u8, user, "root")) break :blk "/root";
        break :blk stacked(e.sh, user);
    };
    try bld(e, t.out).add(e.a, dir orelse raw[t.i..j], quoted);
    t.i = j;
    assert(t.i <= raw.len);
    return false;
}

/// The directory stack entry `~N`, `~+N` or `~-N` names, or null past the stack, as
/// bash's get_dirstack_from_string reads it. Entry 0 is the working directory.
fn stacked(sh: *Shell, user: Bytes) ?Bytes {
    assert(user.len > 0);
    assert(sh.env.dirs.items.len <= max_len);
    const from_bottom = user[0] == '-';
    const digits = if (user[0] == '+' or user[0] == '-') user[1..] else user;
    if (digits.len == 0) return null;
    const n = std.fmt.parseInt(u32, digits, 10) catch return null;
    const dirs = sh.env.dirs.items;
    const total: u32 = @intCast(dirs.len + 1);
    if (n >= total) return null;
    const entry = if (from_bottom) total - 1 - n else n;
    if (entry == 0) return sh.env.cwd;
    return dirs[dirs.len - entry];
}

fn findSub(e: *const Expander, text: Bytes) Bytes {
    assert(e.tasks.items.len <= max_tasks);
    assert(text.len <= max_len);
    const at = @intFromPtr(text.ptr);
    for (e.subs) |s| if (s.at == at) return s.text;
    // Brace expansion copies a word, so its substitutions match by text.
    for (e.subs) |s| if (s.src.len > 0 and std.mem.eql(u8, s.src, text)) return s.text;
    return "";
}

fn emitSub(e: *Expander, index: u32, text: Bytes, dq: bool) Error!void {
    assert(text.len <= max_len);
    const value = std.mem.trimEnd(u8, findSub(e, text), "\n");
    try bld(e, index).add(e.a, value, expFlag(e, dq));
    assert(index < e.builders.items.len);
}

fn dollar(e: *Expander, index: u32) Error!bool {
    assert(e.tasks.items.len <= max_tasks);
    const t = wordAt(e, index);
    const raw = t.raw;
    const i = t.i;
    const dq = t.base or t.dq;
    assert(raw[i] == '$');
    const n: u8 = if (i + 1 < raw.len) raw[i + 1] else 0;
    // Arithmetic text drops the `$` of `$'...'` and `$"..."` and reads the quotes after it.
    if (e.mode == .arith and !t.dq and (n == '\'' or n == '"')) {
        t.i += 1;
        return false;
    }
    // bash's extquote reads `$'...'` in the word of a double-quoted `${...}` too.
    const extquote = t.base and !t.dq and e.sh.env.options.extquote;
    if (n == '\'' and (!dq or extquote)) {
        const end = try syntax.skipOne(raw, i, false);
        try bld(e, t.out).add(e.a, try ansi(e.a, raw[i + 2 .. end - 1]), quoted);
        try bld(e, t.out).keep(e.a);
        t.i = end;
        return false;
    }
    if (n == '"' and !dq) {
        t.i += 1;
        return false;
    }
    if (n == '(' or n == '{') return dollarOpen(e, index);
    if (n == '\\' and i + 2 < raw.len and raw[i + 2] == '\n') return dollarJoined(e, index);
    if (n == '[') close: {
        if (std.mem.findScalar(u8, raw[i..], ']') == null) return unclosed(e, "`]'", raw);
        // Inside double quotes the closing quote ends the string before any `]` after it.
        if (dq and !t.base) if (quoteEnd(raw, i)) |q| {
            if (std.mem.findScalar(u8, raw[i..q], ']') == null) {
                const open = if (std.mem.findScalarLast(u8, raw[0..i], '"')) |k| k + 1 else 0;
                return unclosed(e, "`]'", raw[open..q]);
            }
        };
        const end = syntax.skipOne(raw, @intCast(i), false) catch break :close;
        if (end <= i + 2 or raw[end - 1] != ']') break :close;
        const close = end - 1;
        try e.push(
            .{
                .arith = .{
                    .text = raw[i + 2 .. close],
                    .whole = raw[i .. close + 1],
                    .out = t.out,
                    .dq = dq,
                },
            },
        );
        wordAt(e, index).i = @intCast(close + 1);
        return true;
    }
    if (isNameStart(n)) {
        const j = nameEnd(raw, i + 1);
        try simpleParam(e, index, raw[i + 1 .. j]);
        wordAt(e, index).i = j;
        return false;
    }
    if (n != 0 and isSpecialParam(n)) {
        try simpleParam(e, index, raw[i + 1 .. i + 2]);
        wordAt(e, index).i = i + 2;
        return false;
    }
    try bld(e, t.out).add(e.a, "$", litFlag(dq));
    t.i += 1;
    return false;
}

/// The offset of the unescaped `"` that closes the double-quoted string around `i`.
fn quoteEnd(raw: Bytes, i: u32) ?u32 {
    assert(i < raw.len);
    assert(raw.len <= max_len);
    var k = i;
    while (k < raw.len) : (k += 1) {
        if (raw[k] == '\\') {
            k += 1;
        } else if (raw[k] == '"') return k;
    }
    return null;
}

/// A `$` whose name follows backslash-newlines, which bash's input removes before the
/// lexer reads the name: `$\<newline>?` is `$?`.
fn dollarJoined(e: *Expander, index: u32) Error!bool {
    assert(e.tasks.items.len <= max_tasks);
    const t = wordAt(e, index);
    const raw = t.raw;
    assert(raw[t.i] == '$');
    var name: std.ArrayList(u8) = .empty;
    var k = t.i + 1;
    while (k < raw.len) {
        if (raw[k] == '\\' and k + 1 < raw.len and raw[k + 1] == '\n') {
            k += 2;
            continue;
        }
        const first = name.items.len == 0;
        const ok = if (first) isNameStart(raw[k]) or isSpecialParam(raw[k]) else isNameChar(raw[k]);
        if (!ok) break;
        try name.append(e.a, raw[k]);
        k += 1;
        if (first and !isNameStart(raw[k - 1])) break;
    }
    if (name.items.len == 0) {
        try bld(e, t.out).add(e.a, "$", litFlag(t.base or t.dq));
        t.i += 1;
        return false;
    }
    try simpleParam(e, index, name.items);
    wordAt(e, index).i = @intCast(k);
    return false;
}

fn dollarOpen(e: *Expander, index: u32) Error!bool {
    assert(e.tasks.items.len <= max_tasks);
    assert(e.builders.items.len <= max_len);
    const t = wordAt(e, index);
    const raw = t.raw;
    const i = t.i;
    const dq = t.base or t.dq;
    const end = syntax.skipOne(raw, i, dq) catch {
        // bash names the whole string it expanded, as in a here-document's body.
        if (raw[i + 1] == '{') return badSub(e, raw);
        if (raw.len > i + 2 and raw[i + 2] == '(') return unclosed(e, "`)'", raw);
        return badSub(e, raw[i..]);
    };
    t.i = end;
    if (raw[i + 1] == '(') {
        const opens = raw.len > i + 2 and raw[i + 2] == '(' and end >= i + 5;
        const is_arith = opens and (syntax.arithEnd(raw, i, dq) catch return badSub(e, raw)).arith;
        if (!is_arith) {
            try emitSub(e, t.out, raw[i..end], dq);
            return false;
        }
        const task: ArithTask = .{
            .text = raw[i + 3 .. end - 2],
            .whole = raw[i..end],
            .out = t.out,
            .dq = dq,
        };
        try e.push(.{ .arith = task });
        return true;
    }
    if (syntax.funsub(raw, i)) {
        // `${| cmd; }` yields REPLY as it stands, and `${ cmd; }` its output less newlines.
        if (raw[i + 2] != '|') try emitSub(e, t.out, raw[i..end], dq) else {
            try bld(e, t.out).add(e.a, findSub(e, raw[i..end]), expFlag(e, dq));
        }
        return false;
    }
    const inner = raw[i + 2 .. end - 1];
    assert(inner.len <= raw.len);
    const spec = parseSpec(inner) orelse return badSub(e, badContext(raw, i, end, dq));
    try e.push(.{ .param = .{ .spec = spec, .out = t.out, .dq = dq } });
    return true;
}

/// The text bash names in a bad substitution's message: the double-quoted string that holds
/// it, or else the whole word, as bash reports the string it expands.
fn badContext(raw: Bytes, i: u32, end: u32, dq: bool) Bytes {
    assert(i < end);
    assert(end <= raw.len);
    if (!dq) return raw;
    const open = if (std.mem.findScalarLast(u8, raw[0..i], '"')) |k| k + 1 else 0;
    const close = std.mem.findScalarPos(u8, raw, end, '"') orelse raw.len;
    return raw[open..close];
}

/// Reports an expansion with no closing delimiter, as bash's string extractors do.
fn unclosed(e: *Expander, close: Bytes, text: Bytes) Error {
    assert(close.len > 0);
    assert(text.len <= max_len);
    e.sh.report("bad substitution: no closing {s} in {s}", .{ close, text });
    return error.Expansion;
}

fn badSub(e: *Expander, text: Bytes) Error {
    assert(e.tasks.items.len <= max_tasks);
    assert(text.len <= max_len);
    e.sh.report("{s}: bad substitution", .{text});
    return error.Expansion;
}

fn simpleParam(e: *Expander, index: u32, name: Bytes) Error!void {
    assert(e.tasks.items.len <= max_tasks);
    assert(name.len <= max_len);
    const t = wordAt(e, index);
    const dq = t.base or t.dq;
    const target = t.out;
    const v = try lookup(e, name, null);
    try checkSet(e, name, v);
    if (try emit(e, target, dq, v)) wordAt(e, index).at_empty = true;
}

/// The parameter as an unbound-variable error names it: with its subscript as written.
fn subscripted(e: *Expander, spec: Spec) Error!Bytes {
    assert(spec.name.len <= max_len);
    assert(e.tasks.items.len <= max_tasks);
    // bash names an indirect reference `!name` in its messages.
    const bang: Bytes = if (spec.indirect) "!" else "";
    const sub = spec.sub orelse return e.a.print("{s}{s}", .{ bang, spec.name });
    return e.a.print("{s}{s}[{s}]", .{ bang, spec.name, sub });
}

fn checkSet(e: *Expander, name: Bytes, v: Val) Error!void {
    assert(e.tasks.items.len <= max_tasks);
    assert(name.len <= max_len);
    if (v.set or !e.sh.env.options.nounset) return;
    if (std.mem.eql(u8, name, "@") or std.mem.eql(u8, name, "*")) return;
    // bash 5.3 lets `${name[@]}` and `${name[*]}` of an unset array expand under set -u.
    if (std.mem.endsWith(u8, name, "[@]") or std.mem.endsWith(u8, name, "[*]")) return;
    e.sh.report("{s}: unbound variable", .{name});
    return error.Fatal;
}

/// Appends a value. Returns true when `"$@"` produced no fields.
fn emit(e: *Expander, index: u32, dq: bool, v: Val) Error!bool {
    assert(e.tasks.items.len <= max_tasks);
    const flag = expFlag(e, dq);
    if (!v.array) {
        if (v.list.len > 0) try bld(e, index).add(e.a, v.list[0], flag);
        return false;
    }
    const joins = v.star and v.null_join != null and e.sh.ifs().len == 0;
    const separate = e.mode == .fields and (!dq or !v.star) and !(joins and !dq);
    if (separate) {
        if (v.list.len == 0) return dq;
        assert(v.list.len != 0);
        // Unquoted, bash joins the elements with IFS's first character and splits the
        // result, so a non-blank separator keeps an empty element's field.
        const ifs = e.sh.ifs();
        const hard = !dq and ifs.len > 0 and !isWhite(ifs[0]);
        if (!hard) try bld(e, index).fields.ensureUnusedCapacity(e.a, v.list.len);
        for (v.list, 0..) |s, k| {
            if (k > 0 and hard) try bld(e, index).add(e.a, e.sh.ifsJoin(), flag);
            if (k > 0 and !hard) try bld(e, index).brk(e.a);
            try bld(e, index).add(e.a, s, flag);
            if (dq) try bld(e, index).keep(e.a);
        }
        return false;
    }
    const sep: Bytes = blk: {
        if (!v.star) break :blk " ";
        if (joins and !dq) break :blk v.null_join.?;
        break :blk e.sh.ifsJoin();
    };
    try bld(e, index).add(e.a, try std.mem.join(e.a, sep, v.list), flag);
    assert(index < e.builders.items.len);
    return false;
}

/// A here-document body: `\` quotes only `$`, `` ` ``, `\` and newline, and quotes are bytes.
fn heredocChar(e: *Expander, index: u32) Error!bool {
    assert(e.tasks.items.len <= max_tasks);
    const t = wordAt(e, index);
    const raw = t.raw;
    const i = t.i;
    switch (raw[i]) {
        '\\' => {
            const n: u8 = if (i + 1 < raw.len) raw[i + 1] else 0;
            if (n == '\n') {
                t.i += 2;
            } else if (n == '$' or n == '`' or n == '\\') {
                try bld(e, t.out).add(e.a, raw[i + 1 .. i + 2], quoted);
                t.i += 2;
            } else {
                try bld(e, t.out).add(e.a, "\\", quoted);
                t.i += 1;
            }
            return false;
        },
        '$' => {
            const n: u8 = if (i + 1 < raw.len) raw[i + 1] else 0;
            if (n == '\'' or n == '"') {
                try bld(e, t.out).add(e.a, "$", quoted);
                t.i += 1;
                return false;
            }
            return dollar(e, index);
        },
        '`' => {
            const end = syntax.skipOne(raw, i, true) catch
                return unclosed(e, "\"`\"", raw[i..]);
            try emitSub(e, t.out, raw[i..end], true);
            t.i = end;
            return false;
        },
        else => {},
    }
    var j = i + 1;
    while (j < raw.len and std.mem.findScalar(u8, "\\$`", raw[j]) == null) j += 1;
    assert(j <= raw.len);
    try bld(e, t.out).add(e.a, raw[i..j], quoted);
    t.i = j;
    assert(t.i <= raw.len);
    return false;
}

fn hexValue(c: u8) ?u8 {
    return std.fmt.charToDigit(c, 16) catch null;
}

/// Decodes the body of `$'...'`, as bash's `ansicstr` does.
pub fn ansi(a: Allocator, text: Bytes) Error!Bytes {
    assert(text.len <= max_len);
    var o: std.ArrayList(u8) = .empty;
    var i: u32 = 0;
    while (i < text.len) {
        const c = text[i];
        i += 1;
        if (c != '\\' or i >= text.len) {
            try o.append(a, c);
            assert(o.items.len > 0);
            continue;
        }
        const n = text[i];
        i += 1;
        const simple: ?u8 = switch (n) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            'a' => 7,
            'b' => 8,
            'e', 'E' => 27,
            'f' => 12,
            'v' => 11,
            '\\', '\'', '"', '?' => n,
            else => null,
        };
        if (simple) |s| {
            try o.append(a, s);
            continue;
        }
        i = try ansiNumeric(a, &o, text, i, n);
    }
    assert(o.items.len <= text.len * 4);
    // bash holds strings as C strings, so a NUL ends the value.
    const nul = std.mem.findScalar(u8, o.items, 0) orelse o.items.len;
    return o.items[0..nul];
}

fn ansiNumeric(a: Allocator, o: *std.ArrayList(u8), text: Bytes, at: u32, n: u8) Error!u32 {
    assert(text.len <= max_len);
    var i = at;
    switch (n) {
        '0'...'7' => {
            var v: u32 = n - '0';
            var k: u32 = 1;
            while (k < 3 and i < text.len and text[i] >= '0' and text[i] <= '7') : (k += 1) {
                v = v * 8 + (text[i] - '0');
                i += 1;
            }
            try o.append(a, @truncate(v));
            assert(o.items.len > 0);
        },
        'x', 'u', 'U' => {
            const max: u32 = switch (n) {
                'x' => 2,
                'u' => 4,
                else => 8,
            };
            var v: u32 = 0;
            var k: u32 = 0;
            while (k < max and i < text.len) : (k += 1) {
                const d = hexValue(text[i]) orelse break;
                v = v *% 16 +% d;
                i += 1;
            }
            if (k == 0) {
                try o.appendSlice(a, &.{ '\\', n });
            } else if (n == 'x') {
                try o.append(a, @truncate(v));
            } else try utf8(a, o, v);
        },
        'c' => if (i < text.len) {
            // bash's ansicstr keeps the low five bits, and `\c?` is DEL.
            const c = text[i];
            try o.append(a, if (c == '?') 0x7f else std.ascii.toUpper(c) & 0x1f);
            i += 1;
        } else try o.appendSlice(a, "\\c"),
        else => try o.appendSlice(a, &.{ '\\', n }),
    }
    assert(i <= text.len);
    return i;
}

pub fn utf8(a: Allocator, o: *std.ArrayList(u8), v: u32) Allocator.Error!void {
    var buf: [4]u8 = undefined;
    const cp: u21 = if (v > 0x10FFFF) 0xFFFD else @intCast(v);
    const len = std.unicode.utf8Encode(cp, &buf) catch {
        try o.appendSlice(a, "\u{FFFD}");
        return;
    };
    try o.appendSlice(a, buf[0..len]);
    assert(len <= 4);
}

const operators = [_]Bytes{
    ":-", ":=", ":?", ":+", "-", "=",  "?", "+",  "##", "#",  "%%",
    "%",  "//", "/#", "/%", "/", "^^", "^", ",,", ",",  "~~", "~",
    "@",  ":",
};

fn nameAt(inner: Bytes, i: u32) u32 {
    assert(inner.len <= max_len);
    if (i >= inner.len) return i;
    assert(i < inner.len);
    const c = inner[i];
    if (isNameStart(c)) return nameEnd(inner, i);
    if (std.ascii.isDigit(c)) {
        var j = i;
        while (j < inner.len and std.ascii.isDigit(inner[j])) j += 1;
        return j;
    }
    return if (isSpecialParam(c)) i + 1 else i;
}

fn subEnd(inner: Bytes, i: u32) ?u32 {
    assert(inner.len <= max_len);
    assert(inner[i] == '[');
    var depth: u32 = 0;
    var j = i;
    while (j < inner.len) {
        switch (inner[j]) {
            '[' => depth += 1,
            ']' => {
                depth -= 1;
                if (depth == 0) return j + 1;
                assert(depth != 0);
            },
            else => {},
        }
        j = syntax.skipOne(inner, j, false) catch return null;
    }
    return null;
}

/// Returns the index of the first `sep` outside quotes and substitutions.
fn topSplit(arg: Bytes, sep: u8) ?u32 {
    assert(arg.len <= max_len);
    var j: u32 = 0;
    while (j < arg.len) {
        if (arg[j] == sep) return j;
        j = syntax.skipOne(arg, j, false) catch return null;
    }
    return null;
}

/// The `:` that ends a substring's offset, past each `:` that closes a `?` of a conditional
/// expression in it, as bash's skiparith reads `${s: a ? b : c : 1}`.
fn sliceSplit(arg: Bytes) ?u32 {
    assert(arg.len <= max_len);
    var pending: u32 = 0;
    var j: u32 = 0;
    while (j < arg.len) {
        if (arg[j] == '?') pending += 1;
        if (arg[j] == ':') {
            if (pending == 0) return j;
            pending -= 1;
        }
        j = syntax.skipOne(arg, j, false) catch return null;
    }
    assert(j >= arg.len);
    return null;
}

fn parseSpec(inner: Bytes) ?Spec {
    assert(inner.len <= max_len);
    var s: Spec = .{ .name = "", .text = inner };
    var i: u32 = 0;
    if (inner.len == 0) return null;
    assert(inner.len != 0);
    if (inner[0] == '#' and inner.len > 1) {
        const j = nameAt(inner, 1);
        var k = j;
        if (j > 1 and k < inner.len and inner[k] == '[') k = subEnd(inner, k) orelse return null;
        if (j > 1 and k == inner.len) {
            s.length = true;
            i = 1;
        }
    } else if (inner[0] == '!' and inner.len > 1 and nameAt(inner, 1) > 1) {
        s.indirect = true;
        i = 1;
    }
    const j = nameAt(inner, i);
    if (j == i) return null;
    s.name = inner[i..j];
    var k = j;
    if (k < inner.len and inner[k] == '[') {
        const end = subEnd(inner, k) orelse return null;
        // An empty subscript is a bad substitution.
        if (end == k + 2) return null;
        s.sub = inner[k + 1 .. end - 1];
        k = end;
    }
    return operator(s, inner[k..]);
}

fn operator(spec: Spec, rest: Bytes) ?Spec {
    assert(rest.len <= max_len);
    var s = spec;
    if (rest.len == 0) return s;
    assert(rest.len != 0);
    if (s.length) return null;
    if (s.indirect and s.sub == null and (std.mem.eql(
        u8,
        rest,
        "*",
    ) or std.mem.eql(u8, rest, "@"))) {
        s.op = if (rest[0] == '*') "!*" else "!@";
        return s;
    }
    for (operators) |op| {
        if (!std.mem.startsWith(u8, rest, op)) continue;
        s.op = op;
        s.arg = rest[op.len..];
        break;
    }
    if (s.op.len == 0) return null;
    if (s.op[0] == '/') {
        // bash's parameter_brace_patsub skips a pattern's leading `/` when it looks for the
        // replacement, so `${x////c}` replaces each `/`.
        const plain = s.op.len == 1 or s.op[1] == '/';
        const from: u32 = if (plain and s.arg.len > 0 and s.arg[0] == '/') 1 else 0;
        if (topSplit(s.arg[from..], '/')) |slash| {
            s.arg2 = s.arg[from + slash + 1 ..];
            s.arg = s.arg[0 .. from + slash];
        }
    } else if (std.mem.eql(u8, s.op, ":")) {
        // bash refuses `${s:}`, a substring with no offset at all.
        if (s.arg.len == 0) return null;
        if (sliceSplit(s.arg)) |colon| {
            s.arg2 = s.arg[colon + 1 ..];
            s.arg = s.arg[0..colon];
        }
    } else if (std.mem.eql(u8, s.op, "@")) {
        if (s.arg.len != 1 or std.mem.findScalar(u8, "QEPAaUuLKkb", s.arg[0]) == null) return null;
    }
    assert(s.op.len > 0);
    return s;
}

fn one(a: Allocator, text: Bytes) Error!Val {
    assert(text.len <= max_len);
    const list = try a.alloc(Bytes, 1);
    assert(list.len == 1);
    list[0] = text;
    return .{ .list = list, .set = true };
}

fn lookup(e: *Expander, name: Bytes, key: ?Bytes) Error!Val {
    assert(name.len <= max_len);
    const sh = e.sh;
    assert(name.len > 0);
    if (std.ascii.isDigit(name[0])) {
        const n = std.fmt.parseInt(u32, name, 10) catch std.math.maxInt(u32);
        if (n == 0) return one(e.a, sh.env.arg0);
        assert(n != 0);
        const pos = sh.env.positional.items;
        if (n > pos.len) return .{};
        return one(e.a, pos[n - 1]);
    }
    if (name.len == 1) switch (name[0]) {
        '@', '*' => return .{
            .list = sh.env.positional.items,
            .set = true,
            .array = true,
            .star = name[0] == '*',
        },
        '#' => return one(e.a, try e.a.print("{d}", .{sh.env.positional.items.len})),
        '?' => return one(e.a, try e.a.print("{d}", .{sh.status})),
        '-' => return one(e.a, try sh.flags(e.a)),
        '$' => return one(e.a, try e.a.print("{d}", .{sh.env.top})),
        '!' => return if (sh.last_bg) |pid| one(e.a, try e.a.print("{d}", .{pid})) else .{},
        else => {},
    };
    return sh.lookupVar(e.a, name, key);
}

fn paramAt(e: *Expander, index: u32) *ParamTask {
    assert(index < e.tasks.items.len);
    assert(e.tasks.items[index] == .param);
    return &e.tasks.items[index].param;
}

/// Pushes a word task for an operand. The task may reallocate the task list.
fn operand(e: *Expander, raw: Bytes, target: u32, dq: bool) Error!void {
    assert(e.tasks.items.len <= max_tasks);
    assert(raw.len <= max_len);
    // An unquoted operand in an assignment's value expands a tilde after each colon too.
    const root = e.tasks.items[0];
    const assign = !dq and root == .word and root.word.assign;
    const task: WordTask = .{
        .raw = raw,
        .dq = false,
        .base = dq,
        .out = target,
        .operand = !dq,
        .assign = assign,
    };
    try e.push(.{ .word = task });
}

fn stepParam(e: *Expander, index: u32) Error!void {
    assert(e.tasks.items.len <= max_tasks);
    const p = paramAt(e, index);
    switch (p.phase) {
        0 => {
            p.phase = 1;
            const sub = p.spec.sub orelse return;
            if (std.mem.eql(u8, sub, "@") or std.mem.eql(u8, sub, "*")) {
                p.key = sub;
                return;
            }
            const tmp = try e.builder();
            paramAt(e, index).tmp = tmp;
            // A subscript removes its own quotes, even inside double quotes: "${A['k']}".
            return operand(e, sub, tmp, false);
        },
        1 => return resolve(e, index),
        2 => return finishAssign(e, index),
        3 => return finishError(e, index),
        4 => return finishPattern(e, index),
        else => {
            _ = e.tasks.pop();
            assert(e.tasks.items.len == index);
        },
    }
}

fn textOf(e: *Expander, index: u32) Error!Bytes {
    assert(e.tasks.items.len <= max_tasks);
    assert(e.builders.items.len <= max_len);
    const f = try bld(e, index).joined(e.a);
    return f.bytes.items;
}

fn resolve(e: *Expander, index: u32) Error!void {
    assert(e.tasks.items.len <= max_tasks);
    assert(e.builders.items.len <= max_len);
    var p = paramAt(e, index);
    if (p.spec.sub != null and p.key == null) p.key = try textOf(e, p.tmp);
    const spec = p.spec;
    var v = if (spec.indirect and !std.mem.startsWith(u8, spec.op, "!"))
        try indirect(e, spec, p.key)
    else
        try lookup(e, spec.name, p.key);
    p = paramAt(e, index);
    if (spec.op.len == 0 or spec.op[0] == '@' or spec.op[0] == '!' or spec.length) {
        if (!(spec.indirect and spec.sub != null and v.array)) {
            try checkSet(e, try subscripted(e, spec), v);
        }
        v = try simpleOp(e, spec, v, p.key);
        return finish(e, index, v);
    }
    p.val = v;
    const c = spec.op[0];
    const colon = c == ':' and spec.op.len == 2;
    const kind = if (colon) spec.op[1] else c;
    // An array expanded whole with no elements counts as unset, and like "$@" it then
    // expands to no word at all.
    const whole = p.key orelse spec.name;
    // An indirect `${!ref[@]...}` names its target through the value, not the key.
    const none = v.list.len == 0 and isAll(whole) and !spec.indirect;
    // Through `${!ref...}`, bash tests a whole array by its element count alone.
    const through = spec.indirect and v.array and spec.sub == null;
    const nulled = if (through) v.list.len == 0 else isNull(v) or starNull(e, v, p.dq);
    const empty = !v.set or (colon and nulled) or none or (through and v.list.len == 0);
    switch (kind) {
        '-', '+' => {
            const use = if (kind == '-') empty else !empty;
            const nothing: Val = .{ .array = true, .star = none and whole[0] == '*' };
            if (!use) return finish(e, index, if (kind == '-') v else if (none) nothing else .{});
            p.phase = 9;
            return operand(e, spec.arg, p.out, p.dq);
        },
        '=', '?' => {
            if (!empty) return finish(e, index, v);
            p.phase = if (kind == '=') 2 else 3;
            const tmp = try e.builder();
            paramAt(e, index).tmp = tmp;
            return operand(e, spec.arg, tmp, true);
        },
        else => {},
    }
    try checkSet(e, try subscripted(e, spec), v);
    return startPattern(e, index);
}

fn isNull(v: Val) bool {
    if (!v.array) return v.list.len == 0 or v.list[0].len == 0;
    if (v.list.len == 0) return true;
    assert(v.list.len != 0);
    return v.list.len == 1 and v.list[0].len == 0;
}

/// Whether a quoted star form joins to an empty word: with IFS null, its empty elements
/// join to nothing, so `"${*:-x}"` takes the operand.
fn starNull(e: *Expander, v: Val, dq: bool) bool {
    assert(e.tasks.items.len <= max_tasks);
    assert(v.list.len <= std.math.maxInt(u32));
    if (!dq or !v.array or !v.star or e.sh.ifs().len != 0) return false;
    for (v.list) |s| if (s.len != 0) return false;
    return true;
}

fn finish(e: *Expander, index: u32, v: Val) Error!void {
    assert(e.tasks.items.len <= max_tasks);
    const p = paramAt(e, index);
    const target = p.out;
    const dq = p.dq;
    _ = e.tasks.pop();
    assert(e.tasks.items.len == index);
    if (try emit(e, target, dq, v)) markAtEmpty(e, target);
}

fn markAtEmpty(e: *Expander, target: u32) void {
    assert(e.tasks.items.len <= max_tasks);
    assert(e.builders.items.len <= max_len);
    var k = e.tasks.items.len;
    while (k > 0) {
        k -= 1;
        switch (e.tasks.items[k]) {
            .word => |*w| if (w.out == target) {
                w.at_empty = true;
                return;
            },
            else => {},
        }
    }
}

fn finishAssign(e: *Expander, index: u32) Error!void {
    assert(e.tasks.items.len <= max_tasks);
    assert(e.builders.items.len <= max_len);
    const p = paramAt(e, index);
    const value = try textOf(e, p.tmp);
    const spec = p.spec;
    if (std.ascii.isDigit(spec.name[0]) or spec.name.len == 1 and isSpecialParam(spec.name[0])) {
        e.sh.report("${s}: cannot assign in this way", .{spec.name});
        return error.Expansion;
    }
    if (spec.indirect) {
        // `${!ref:=word}` assigns the variable that ref names.
        const ref = try lookup(e, spec.name, p.key);
        const target = try std.mem.join(e.a, " ", ref.list);
        const end = nameAt(target, 0);
        assert(end <= target.len);
        const sub = if (end < target.len) target[end + 1 .. target.len - 1] else null;
        try e.sh.assignKey(target[0..end], sub, value);
        return finish(e, index, try one(e.a, value));
    }
    try e.sh.assignKey(spec.name, p.key, value);
    return finish(e, index, try one(e.a, value));
}

fn finishError(e: *Expander, index: u32) Error!void {
    assert(e.tasks.items.len <= max_tasks);
    assert(e.builders.items.len <= max_len);
    const p = paramAt(e, index);
    const message = try textOf(e, p.tmp);
    const spec = p.spec;
    if (message.len == 0) {
        const what = if (spec.op.len == 2) "parameter null or not set" else "parameter not set";
        e.sh.report("{s}: {s}", .{ spec.name, what });
    } else e.sh.report("{s}: {s}", .{ spec.name, message });
    return error.Fatal;
}

fn isAll(key: ?Bytes) bool {
    const k = key orelse return false;
    return std.mem.eql(u8, k, "@") or std.mem.eql(u8, k, "*");
}

fn indirect(e: *Expander, spec: Spec, key: ?Bytes) Error!Val {
    assert(e.tasks.items.len <= max_tasks);
    assert(e.builders.items.len <= max_len);
    // `${!a[@]}` lists keys, and under an operator `a[@]` joins into the name to read.
    if (isAll(key) and spec.op.len == 0) return e.sh.keys(e.a, spec.name, key.?[0] == '*');
    const named = e.sh.env.vars.get(spec.name);
    if (key == null and named != null and named.?.attrs.nameref and !named.?.attrs.unset) {
        const r = e.sh.resolveRef(spec.name);
        if (r.key) |k| return one(e.a, try e.a.print("{s}[{s}]", .{ r.name, k }));
        return one(e.a, r.name);
    }
    const ref = try lookup(e, spec.name, key);
    // An unset reference fails before any operator or `set -u` applies, as bash's
    // parameter_brace_expand_indir does.
    if (!ref.set or ref.list.len == 0) {
        // A declared variable without the element expands to nothing.
        if (named != null) return .{};
        const shown = if (spec.sub) |sub|
            try e.a.print("{s}[{s}]", .{ spec.name, sub })
        else
            spec.name;
        e.sh.report("{s}: invalid indirect expansion", .{shown});
        return error.Expansion;
    }
    const target = if (isAll(key)) try std.mem.join(e.a, " ", ref.list) else ref.list[0];
    const name_end = nameAt(target, 0);
    if (name_end == 0) {
        e.sh.report("{s}: invalid variable name", .{target});
        return error.Expansion;
    }
    if (name_end == target.len) return lookup(e, target, null);
    assert(name_end != target.len);
    if (target[name_end] != '[' or target[target.len - 1] != ']') {
        e.sh.report("{s}: invalid variable name", .{target});
        return error.Expansion;
    }
    const base = target[0..name_end];
    const sub = try e.sh.subscriptKey(e.a, base, target[name_end + 1 .. target.len - 1]);
    return lookup(e, base, sub);
}

fn mapList(
    e: *Expander,
    v: Val,
    f: *const fn (*Expander, Bytes, u8) Error!Bytes,
    arg: u8,
) Error!Val {
    assert(e.tasks.items.len <= max_tasks);
    const list = try e.a.alloc(Bytes, v.list.len);
    for (v.list, list) |s, *o| o.* = try f(e, s, arg);
    var r = v;
    r.list = list;
    assert(r.list.len == v.list.len);
    return r;
}

fn simpleOp(e: *Expander, spec: Spec, v: Val, key: ?Bytes) Error!Val {
    assert(e.tasks.items.len <= max_tasks);
    assert(spec.name.len > 0);
    if (spec.op.len == 2 and spec.op[0] == '!') return e.sh.names(
        e.a,
        spec.name,
        spec.op[1] == '*',
    );
    if (spec.length) {
        // A computed scalar such as LINENO counts as one element under `[@]`.
        const all = isAll(key) and !spec.indirect;
        if (v.array or all) return one(e.a, try e.a.print("{d}", .{v.list.len}));
        const s: Bytes = if (v.list.len > 0) v.list[0] else "";
        const n: u32 = if (byteLocale(e.sh)) @intCast(s.len) else chars(s);
        return one(e.a, try e.a.print("{d}", .{n}));
    }
    if (spec.op.len == 0) return v;
    assert(spec.op.len != 0);
    assert(spec.op[0] == '@');
    const letter = spec.arg[0];
    if (letter == 'a' or letter == 'A' or letter == 'K' or letter == 'k') {
        // `"${u[@]@a}"` of an unset name expands to no word, as `"${u[@]}"` does.
        const none = !v.set and key != null and key.?[0] == '@' and !spec.indirect;
        if (none and e.sh.env.vars.get(spec.name) == null) return .{ .array = true };
        if (!spec.indirect) return e.sh.describe(e.a, spec.name, letter, v);
        // An indirect form describes the variable the reference names.
        const ref = try lookup(e, spec.name, key);
        const target = try std.mem.join(e.a, " ", ref.list);
        const end = nameAt(target, 0);
        if (end == 0) return .{};
        return e.sh.describe(e.a, target[0..end], letter, v);
    }
    if (!v.set) return v;
    return mapList(e, v, transform, letter);
}

/// Whether LC_ALL, LC_CTYPE or LANG, the first one set and not empty, names a locale that is
/// not UTF-8, where bash reads bytes instead of UTF-8 characters. With none set the locale
/// is C.
pub fn byteLocale(sh: *Shell) bool {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    for ([_]Bytes{ "LC_ALL", "LC_CTYPE", "LANG" }) |name| {
        const v = sh.scalar(name) orelse continue;
        if (v.len == 0) continue;
        return std.ascii.findIgnoreCase(v, "utf-8") == null and
            std.ascii.findIgnoreCase(v, "utf8") == null;
    }
    return true;
}

/// Counts the UTF-8 characters of `s`, each invalid byte as one.
pub fn chars(s: Bytes) u32 {
    assert(s.len <= max_len);
    var n: u32 = 0;
    var i: u32 = 0;
    while (i < s.len) : (n += 1) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i += if (i + len <= s.len and std.unicode.utf8ValidateSlice(s[i .. i + len])) len else 1;
    }
    assert(n <= s.len);
    return n;
}

/// Returns the byte offset of character `k` in `s`, or its length.
fn charOffset(s: Bytes, k: u32) u32 {
    assert(s.len <= max_len);
    var n: u32 = 0;
    var i: u32 = 0;
    while (i < s.len and n < k) : (n += 1) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i += if (i + len <= s.len and std.unicode.utf8ValidateSlice(s[i .. i + len])) len else 1;
    }
    assert(i <= s.len);
    return i;
}

fn transform(e: *Expander, s: Bytes, letter: u8) Error!Bytes {
    assert(e.tasks.items.len <= max_tasks);
    assert(s.len <= max_len);
    switch (letter) {
        'Q' => return quote(e.a, s),
        'E' => return ansi(e.a, s),
        'P' => return e.sh.promptText(s),
        'U', 'L' => {
            const o = try e.a.dupe(u8, s);
            assert(o.len == s.len);
            for (o) |*c| {
                c.* = if (letter == 'U') std.ascii.toUpper(c.*) else std.ascii.toLower(c.*);
            }
            return o;
        },
        'u' => {
            const o = try e.a.dupe(u8, s);
            if (o.len > 0) o[0] = std.ascii.toUpper(o[0]);
            return o;
        },
        else => return s,
    }
}

/// Quotes `s` in `$'...'`, as bash's `ansic_quote` does for text with control characters.
pub fn ansiQuote(a: Allocator, s: Bytes) Allocator.Error!Bytes {
    assert(s.len <= max_len);
    var o: std.ArrayList(u8) = .empty;
    try o.appendSlice(a, "$'");
    var i: u32 = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c >= 0x80) {
            // A valid UTF-8 sequence stays as it is, and a stray byte becomes octal.
            const n = std.unicode.utf8ByteSequenceLength(c) catch 0;
            const valid = n > 0 and i + n <= s.len and
                std.unicode.utf8ValidateSlice(s[i .. i + n]);
            if (!valid) {
                try o.print(a, "\\{o:0>3}", .{c});
                continue;
            }
            try o.appendSlice(a, s[i .. i + n]);
            i += n - 1;
            continue;
        }
        switch (c) {
            7 => try o.appendSlice(a, "\\a"),
            8 => try o.appendSlice(a, "\\b"),
            12 => try o.appendSlice(a, "\\f"),
            '\n' => try o.appendSlice(a, "\\n"),
            '\r' => try o.appendSlice(a, "\\r"),
            '\t' => try o.appendSlice(a, "\\t"),
            11 => try o.appendSlice(a, "\\v"),
            27 => try o.appendSlice(a, "\\E"),
            '\'' => try o.appendSlice(a, "\\'"),
            '\\' => try o.appendSlice(a, "\\\\"),
            else => if (c < 0x20 or c == 0x7f) {
                try o.print(a, "\\{o:0>3}", .{c});
            } else try o.append(a, c),
        }
    }
    try o.append(a, '\'');
    assert(o.items.len > 0);
    assert(o.items.len >= 3);
    return o.items;
}

/// Quotes `s` for reuse as shell input, as bash's `${x@Q}` does.
pub fn quote(a: Allocator, s: Bytes) Allocator.Error!Bytes {
    assert(s.len <= max_len);
    var o: std.ArrayList(u8) = .empty;
    var control = false;
    for (s) |c| control = control or c < 0x20 or c == 0x7f;
    if (control or !std.unicode.utf8ValidateSlice(s)) return ansiQuote(a, s);
    if (std.mem.eql(u8, s, "'")) return "\\'";
    try o.append(a, '\'');
    for (s) |c| if (c == '\'') try o.appendSlice(a, "'\\''") else try o.append(a, c);
    try o.append(a, '\'');
    assert(o.items.len >= 2);
    return o.items;
}

fn startPattern(e: *Expander, index: u32) Error!void {
    assert(e.tasks.items.len <= max_tasks);
    assert(e.builders.items.len <= max_len);
    const p = paramAt(e, index);
    const spec = p.spec;
    p.phase = 4;
    const tmp = try e.builder();
    const tmp2 = try e.builder();
    const q = paramAt(e, index);
    q.tmp = tmp;
    q.tmp2 = tmp2;
    const sub = std.mem.eql(u8, spec.op, ":");
    if (spec.arg2) |r| try operand(e, r, tmp2, sub);
    try operand(e, spec.arg, tmp, sub);
}

fn compiled(e: *Expander, index: u32) Error!glob.Pattern {
    assert(e.tasks.items.len <= max_tasks);
    assert(e.builders.items.len <= max_len);
    const f = try bld(e, index).joined(e.a);
    const q = try e.a.alloc(bool, f.bytes.items.len);
    for (f.flags.items, q) |flag, *b| b.* = flag & quoted != 0;
    return glob.compileIn(e.a, f.bytes.items, q, globMode(e.sh));
}

fn finishPattern(e: *Expander, index: u32) Error!void {
    assert(e.tasks.items.len <= max_tasks);
    assert(e.builders.items.len <= max_len);
    const p = paramAt(e, index).*;
    const op = p.spec.op;
    if (std.mem.eql(u8, op, ":")) return finish(e, index, try substring(e, p));
    const pat = try compiled(e, p.tmp);
    const list = try e.a.alloc(Bytes, p.val.list.len);
    assert(list.len == p.val.list.len);
    const nocase = false;
    for (p.val.list, list) |s, *o| o.* = switch (op[0]) {
        '#' => try removePrefix(e.a, pat, s, op.len == 2, nocase),
        '%' => try removeSuffix(e.a, pat, s, op.len == 2, nocase),
        '/' => try replace(e, p, pat, s),
        else => try caseMod(e, p, pat, s),
    };
    var v = p.val;
    v.list = list;
    return finish(e, index, v);
}

fn removePrefix(
    a: Allocator,
    pat: glob.Pattern,
    s: Bytes,
    longest: bool,
    nocase: bool,
) Error!Bytes {
    assert(s.len <= max_len);
    var ends: std.ArrayList(u32) = .empty;
    try glob.endsOf(a, pat, s, 0, nocase, &ends);
    if (ends.items.len == 0) return s;
    var best = ends.items[0];
    for (ends.items) |x| best = if (longest) @max(best, x) else @min(best, x);
    assert(best <= s.len);
    return s[best..];
}

fn matchesFrom(a: Allocator, pat: glob.Pattern, s: Bytes, from: u32, nocase: bool) Error!bool {
    assert(s.len <= max_len);
    var ends: std.ArrayList(u32) = .empty;
    try glob.endsOf(a, pat, s, from, nocase, &ends);
    return std.mem.findScalar(u32, ends.items, @intCast(s.len)) != null;
}

fn removeSuffix(
    a: Allocator,
    pat: glob.Pattern,
    s: Bytes,
    longest: bool,
    nocase: bool,
) Error!Bytes {
    assert(s.len <= max_len);
    const n: u32 = @intCast(s.len);
    // A suffix starts on a character, so `?` never matches the tail of a UTF-8 sequence.
    const valid = std.unicode.utf8ValidateSlice(s);
    var k: u32 = 0;
    while (k <= n) : (k += 1) {
        const from = if (longest) k else n - k;
        if (valid and from < n and s[from] & 0xc0 == 0x80) continue;
        if (try matchesFrom(a, pat, s, from, nocase)) return s[0..from];
    }
    return s;
}

fn longestAt(a: Allocator, pat: glob.Pattern, s: Bytes, from: u32, nocase: bool) Error!?u32 {
    assert(s.len <= max_len);
    var ends: std.ArrayList(u32) = .empty;
    try glob.endsOf(a, pat, s, from, nocase, &ends);
    if (ends.items.len == 0) return null;
    assert(ends.items.len != 0);
    var best = ends.items[0];
    for (ends.items) |x| best = @max(best, x);
    return best;
}

fn replacement(e: *Expander, p: ParamTask, matched: Bytes, o: *std.ArrayList(u8)) Error!void {
    assert(e.tasks.items.len <= max_tasks);
    assert(matched.len <= max_len);
    const f = try bld(e, p.tmp2).joined(e.a);
    const bytes = f.bytes.items;
    const on = e.sh.env.options.patsub_replacement;
    var k: u32 = 0;
    while (k < bytes.len) : (k += 1) {
        const c = bytes[k];
        const bare = f.flags.items[k] & quoted == 0 and on;
        // A backslash from an unquoted expansion quotes a following `&` or backslash.
        const next: u8 = if (k + 1 < bytes.len) bytes[k + 1] else 0;
        if (bare and c == '\\' and (next == '&' or next == '\\')) {
            k += 1;
            try o.append(e.a, next);
        } else if (bare and c == '&') {
            try o.appendSlice(e.a, matched);
        } else try o.append(e.a, c);
    }
}

/// The fixed length in characters of a pattern, or null when it can match more than one
/// length, as bash's umatchlen counts it. Its bracket scan takes the byte after `[` whole,
/// so `[^]]` counts two characters and pattern substitution then matches nothing.
fn fixedLen(f: *const Field, bytes_mode: bool) ?u32 {
    assert(f.bytes.items.len == f.flags.items.len);
    const t = f.bytes.items;
    assert(t.len <= max_len);
    var n: u32 = 0;
    var i: u32 = 0;
    while (i < t.len) {
        const c = t[i];
        const bare = f.flags.items[i] & quoted == 0;
        const paren = i + 1 < t.len and t[i + 1] == '(';
        i += 1;
        if (!bare) {
            if (bytes_mode or c & 0xc0 != 0x80) n += 1;
            continue;
        }
        switch (c) {
            '*' => return null,
            '\\' => {
                if (i < t.len) i += 1;
                n += 1;
            },
            '?', '+', '!', '@' => if (paren) return null else {
                n += 1;
            },
            '[' => {
                const end = bracketEnd(f, i) orelse return n + @as(u32, @intCast(t.len - i + 1));
                i = end;
                n += 1;
            },
            else => if (bytes_mode or c & 0xc0 != 0x80) {
                n += 1;
            },
        }
    }
    return n;
}

/// Where bash's umatchlen finds the `]` of a bracket that opens before `t[from]`, past it.
/// It takes the first byte whole and steps over `[:class:]`, `[.sym.]` and `[=eq=]`.
fn bracketEnd(f: *const Field, from: u32) ?u32 {
    const t = f.bytes.items;
    assert(from <= t.len);
    assert(t.len <= max_len);
    var open: u8 = 0;
    var i = from;
    while (i < t.len) {
        const c = t[i];
        const next: u8 = if (i + 1 < t.len) t[i + 1] else 0;
        i += 1;
        if (f.flags.items[i - 1] & quoted != 0) continue;
        // A backslash quotes the byte after it, as bash's `\c` in the pattern does.
        if (c == '\\') {
            i += 1;
            continue;
        }
        if (i > from + 1 and c == ']' and open == 0) return i;
        if (open == 0 and c == '[' and (next == ':' or next == '.' or next == '=')) {
            open = next;
            i += 1;
            // A `]` right after `[.` or `[=` belongs to the symbol.
            if (next != ':' and i < t.len and t[i] == ']') i += 1;
        } else if (open != 0 and c == open and next == ']') {
            open = 0;
            i += 1;
        }
    }
    return null;
}

/// The end of a match at `from`: the longest, or for a fixed length only that length.
fn matchEnd(e: *Expander, pat: glob.Pattern, s: Bytes, from: u32, fixed: ?u32) Error!?u32 {
    assert(from <= s.len);
    assert(s.len <= max_len);
    const nocase = e.sh.env.options.nocasematch;
    const n = fixed orelse return longestAt(e.a, pat, s, from, nocase);
    const end = advanceChars(s, from, n, pat.bytes) orelse return null;
    var ends: std.ArrayList(u32) = .empty;
    try glob.endsOf(e.a, pat, s, from, nocase, &ends);
    return if (std.mem.findScalar(u32, ends.items, end) != null) end else null;
}

/// The index `n` characters before the end of `s`, or null before its start.
fn backChars(s: Bytes, n: u32, bytes_mode: bool) ?u32 {
    assert(s.len <= max_len);
    var i: u32 = @intCast(s.len);
    for (0..n) |_| {
        if (i == 0) return null;
        i -= 1;
        while (!bytes_mode and i > 0 and s[i] & 0xc0 == 0x80) i -= 1;
    }
    assert(i <= s.len);
    return i;
}

/// The index `n` characters after `from` in `s`, or null past its end.
fn advanceChars(s: Bytes, from: u32, n: u32, bytes_mode: bool) ?u32 {
    assert(from <= s.len);
    assert(s.len <= max_len);
    var i = from;
    for (0..n) |_| {
        if (i >= s.len) return null;
        const len: u32 = if (bytes_mode) 1 else std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i = @min(i + len, @as(u32, @intCast(s.len)));
    }
    return i;
}

fn replace(e: *Expander, p: ParamTask, pat: glob.Pattern, s: Bytes) Error!Bytes {
    assert(e.tasks.items.len <= max_tasks);
    assert(s.len <= max_len);
    const op = p.spec.op;
    const anchor: u8 = if (op.len == 2) op[1] else 0;
    var o: std.ArrayList(u8) = .empty;
    const pat_field = try bld(e, p.tmp).joined(e.a);
    const empty_pat = pat_field.bytes.items.len == 0;
    if (empty_pat and anchor != '#' and anchor != '%') return s;
    const fixed = fixedLen(&pat_field, pat.bytes);
    // bash's pattern substitution honours nocasematch, where # and % do not.
    const nocase = e.sh.env.options.nocasematch;
    if (anchor == '#') {
        const end = try matchEnd(e, pat, s, 0, fixed) orelse return s;
        try replacement(e, p, s[0..end], &o);
        try o.appendSlice(e.a, s[end..]);
        return o.items;
    }
    if (anchor == '%') {
        // A fixed length tests only the suffix of that length, as bash's MATCH_END does.
        var k: u32 = if (fixed) |n| backChars(s, n, pat.bytes) orelse return s else 0;
        while (k <= s.len) : (k += 1) {
            if (!try matchesFrom(e.a, pat, s, k, nocase)) {
                if (fixed != null) return s;
                continue;
            }
            try o.appendSlice(e.a, s[0..k]);
            try replacement(e, p, s[k..], &o);
            return o.items;
        }
        return s;
    }
    // An empty value is replaced when the pattern matches it, as `${x/*/R}` gives R.
    if (s.len == 0) {
        if (try matchesFrom(e.a, pat, s, 0, nocase)) try replacement(e, p, s, &o);
        return o.items;
    }
    var i: u32 = 0;
    var done = false;
    while (i < s.len) {
        const end = if (done) null else try matchEnd(e, pat, s, i, fixed);
        if (end == null or end.? == i) {
            try o.append(e.a, s[i]);
            assert(o.items.len > 0);
            i += 1;
            continue;
        }
        try replacement(e, p, s[i..end.?], &o);
        i = end.?;
        done = anchor != '/';
    }
    return o.items;
}

fn caseMod(e: *Expander, p: ParamTask, pat: glob.Pattern, s: Bytes) Error!Bytes {
    assert(s.len <= max_len);
    const op = p.spec.op;
    // `~` and `~~` toggle the case, as bash's undocumented CASE_TOGGLE operators do.
    const upper = op[0] == '^';
    const toggle = op[0] == '~';
    const all = op.len == 2;
    const any = (try bld(e, p.tmp).joined(e.a)).bytes.items.len == 0;
    // Outside the C locale a character is one UTF-8 sequence, as bash's towupper reads it.
    const bytes = byteLocale(e.sh);
    var o: std.ArrayList(u8) = .empty;
    var i: u32 = 0;
    var first = true;
    while (i < s.len) {
        const len: u32 = if (bytes) 1 else std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const end = @min(i + len, @as(u32, @intCast(s.len)));
        const char = s[i..end];
        i = end;
        const pick = (first or all) and (any or try glob.matches(e.a, pat, char, false));
        first = false;
        const ascii = char.len == 1 and char[0] < 0x80;
        const cp = if (char.len == 1 and !ascii) null else std.unicode.utf8Decode(char) catch null;
        if (!pick or cp == null) {
            try o.appendSlice(e.a, char);
            continue;
        }
        const up = caseRune(cp.?, true);
        const down = caseRune(cp.?, false);
        const to = if (toggle) (if (up != cp.?) up else down) else if (upper) up else down;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(to, &buf) catch unreachable;
        try o.appendSlice(e.a, buf[0..n]);
    }
    assert(i == s.len);
    return o.items;
}

/// The other case of a letter in ASCII, Latin-1, Latin Extended-A, Greek or Cyrillic, as
/// glibc's towupper and towlower map them. Other characters keep their case.
fn caseRune(cp: u21, upper: bool) u21 {
    assert(cp <= 0x10FFFF);
    if (cp < 0x80) {
        const c: u8 = @intCast(cp);
        return if (upper) std.ascii.toUpper(c) else std.ascii.toLower(c);
    }
    const big = (cp >= 0xC0 and cp <= 0xDE and cp != 0xD7) or (cp >= 0x391 and cp <= 0x3AB and
        cp != 0x3A2) or (cp >= 0x410 and cp <= 0x42F);
    const small = (cp >= 0xE0 and cp <= 0xFE and cp != 0xF7) or (cp >= 0x3B1 and cp <= 0x3CB and
        cp != 0x3C2) or (cp >= 0x430 and cp <= 0x44F);
    if (big) return if (upper) cp else cp + 0x20;
    if (small) return if (upper) cp - 0x20 else cp;
    if (cp >= 0x400 and cp <= 0x40F) return if (upper) cp else cp + 0x50;
    if (cp >= 0x450 and cp <= 0x45F) return if (upper) cp - 0x50 else cp;
    if (cp == 0xFF) return if (upper) 0x178 else cp;
    if (cp == 0x131) return if (upper) 'I' else cp;
    if (cp == 0x178) return if (upper) cp else 0xFF;
    // Latin Extended-A pairs each capital with the small letter after it, with the run
    // from U+0139 to U+0148 and from U+0179 to U+017E starting one later.
    const shifted = (cp >= 0x139 and cp <= 0x148) or (cp >= 0x179 and cp <= 0x17E);
    const paired = (cp >= 0x100 and cp <= 0x137 and cp != 0x130 and cp != 0x131) or
        (cp >= 0x14A and cp <= 0x177) or shifted;
    if (!paired) return cp;
    const is_upper = (cp % 2 == 0) != shifted;
    if (is_upper == upper) return cp;
    return if (upper) cp - 1 else cp + 1;
}

/// Selects elements for `${a[@]:offset:length}`. An indexed array counts offsets in its
/// indices, so a sparse array starts at the first index at or after the offset. The
/// positional parameters count `$0` first. bash's `array_subrange` and `parameter_list`.
fn arraySubstring(e: *Expander, p: ParamTask, offset: i64, length: ?i64) Error!Val {
    assert(p.val.array);
    assert(e.tasks.items.len <= max_tasks);
    var v = p.val;
    var list = v.list;
    var keys: []const i64 = &.{};
    var indexed = false;
    if (isAll(p.spec.name)) {
        const all = try e.a.alloc(Bytes, list.len + 1);
        all[0] = e.sh.env.arg0;
        @memcpy(all[1..], list);
        list = all;
    } else if (e.sh.env.vars.get(e.sh.target(p.spec.name))) |w| if (w.value == .indexed) {
        const items = w.value.indexed.items;
        const values = try e.a.alloc(Bytes, items.len);
        const ks = try e.a.alloc(i64, items.len);
        for (items, values, ks) |item, *o, *k| {
            o.* = item.value;
            k.* = item.key;
        }
        list = values;
        keys = ks;
        indexed = true;
    };
    const n: i64 = @intCast(list.len);
    // Indices reach maxInt(i64), and the sums wrap as bash's intmax_t arithmetic does.
    const top: i64 = if (!indexed) n else if (keys.len == 0) 0 else keys[keys.len - 1] +% 1;
    var off = offset;
    if (off < 0) off +%= top;
    // bash's assoc_subrange counts a positive offset from 1, so 0 and 1 both start at the
    // first element.
    const stored = e.sh.env.vars.get(e.sh.target(p.spec.name));
    const assoc = !isAll(p.spec.name) and !p.spec.indirect and stored != null and
        stored.?.value == .assoc;
    if (assoc and offset > 0) off = offset - 1;
    const empty: Val = .{ .array = true, .star = v.star, .set = v.set };
    if (n == 0 or off < 0 or (indexed and off >= top) or (!indexed and off > n)) return empty;
    if (assoc and off >= n) return empty;
    var first: u32 = @intCast(@min(off, n));
    if (indexed) first = for (keys, 0..) |k, i| {
        if (k >= off) break @intCast(i);
    } else @intCast(keys.len);
    var end: u32 = @intCast(list.len);
    if (length) |len| {
        if (len < 0) {
            e.sh.report("{s}: substring expression < 0", .{try textOf(e, p.tmp2)});
            return error.Discard;
        }
        end = @intCast(@min(n, @as(i64, first) +| len));
    }
    v.list = list[first..end];
    return v;
}

fn substring(e: *Expander, p: ParamTask) Error!Val {
    assert(e.tasks.items.len <= max_tasks);
    assert(e.builders.items.len <= max_len);
    const offset = try e.sh.arith(e.a, try textOf(e, p.tmp));
    const length: ?i64 = if (p.spec.arg2 != null) try e.sh.arith(
        e.a,
        try textOf(e, p.tmp2),
    ) else null;
    var v = p.val;
    const stored = e.sh.env.vars.get(e.sh.target(p.spec.name));
    const scalar = if (stored) |w| w.value == .scalar else false;
    if (v.array and !(scalar and !isAll(p.spec.name))) {
        return arraySubstring(e, p, offset, length);
    }
    // A scalar referenced as `s[@]` takes the substring of its value.
    v.array = false;
    if (v.list.len == 0) return v;
    const s = v.list[0];
    const n: i64 = chars(s);
    var off = offset;
    if (off < 0) off += n;
    if (off < 0 or off > n) return one(e.a, "");
    var end = n;
    if (length) |len| {
        end = if (len < 0) n + len else @min(n, off +| len);
        if (end < off) {
            e.sh.report("{s}: substring expression < 0", .{try textOf(e, p.tmp2)});
            return error.Discard;
        }
    }
    return one(e.a, s[charOffset(s, @intCast(off))..charOffset(s, @intCast(end))]);
}

/// Reports whether arithmetic text expands to itself: it holds no expansion, quote or
/// escape, so it reaches the evaluator as written.
pub fn plainArith(text: Bytes) bool {
    assert(text.len <= max_len);
    return std.mem.findAny(u8, text, "$`\"'\\") == null;
}

fn stepArith(e: *Expander, index: u32) Error!void {
    assert(e.tasks.items[index] == .arith);
    const t = &e.tasks.items[index].arith;
    if (t.phase == 0 and plainArith(t.text)) {
        const task = t.*;
        _ = e.tasks.pop();
        const value = try e.sh.arith(e.a, task.text);
        const s = try e.a.print("{d}", .{value});
        assert(e.tasks.items.len == index);
        return bld(e, task.out).add(e.a, s, expFlag(e, task.dq));
    }
    if (t.phase == 0) {
        t.phase = 1;
        const tmp = try e.builder();
        e.tasks.items[index].arith.tmp = tmp;
        return operand(e, e.tasks.items[index].arith.text, tmp, true);
    }
    const task = t.*;
    _ = e.tasks.pop();
    const value = try e.sh.arith(e.a, try textOf(e, task.tmp));
    const s = try e.a.print("{d}", .{value});
    assert(e.tasks.items.len == index);
    try bld(e, task.out).add(e.a, s, expFlag(e, task.dq));
}

/// The most words one brace expansion may produce.
const max_braces = 1 << 16;

const Group = struct { open: u32, close: u32, commas: std.ArrayList(u32) };

/// Finds the first brace group that expands: one with a comma or a sequence.
/// Whether the brace at `i` opens a `${`, where a backslash before the dollar sign quotes it.
fn paramOpen(raw: Bytes, i: u32) bool {
    assert(i < raw.len);
    assert(raw[i] == '{');
    if (i == 0 or raw[i - 1] != '$') return false;
    var k = i - 1;
    while (k > 0 and raw[k - 1] == '\\') k -= 1;
    return (i - 1 - k) % 2 == 0;
}

fn braceGroup(a: Allocator, raw: Bytes, from: u32) Error!?Group {
    assert(raw.len <= max_len);
    var i = from;
    while (i < raw.len) {
        if (raw[i] != '{' or paramOpen(raw, i)) {
            i = syntax.skipOne(raw, i, false) catch return null;
            continue;
        }
        var g: Group = .{ .open = i, .close = 0, .commas = .empty };
        var depth: u32 = 1;
        var j = i + 1;
        while (j < raw.len and depth > 0) {
            switch (raw[j]) {
                '{' => if (!paramOpen(raw, j)) {
                    depth += 1;
                },
                '}' => depth -= 1,
                ',' => if (depth == 1) try g.commas.append(a, j),
                else => {},
            }
            if (depth == 0) break;
            assert(depth != 0);
            assert(depth != 0);
            j = syntax.skipOne(raw, j, false) catch return null;
        }
        if (depth == 0) {
            g.close = j;
            if (g.commas.items.len > 0 or sequence(raw[i + 1 .. j]) != null) return g;
        }
        i += 1;
    }
    return null;
}

const Seq = struct { first: i64, last: i64, step: i64, width: u32, letters: bool };

fn sequence(body: Bytes) ?Seq {
    assert(body.len <= max_len);
    var parts = std.mem.splitSequence(u8, body, "..");
    const a = parts.next() orelse return null;
    const b = parts.next() orelse return null;
    const c = parts.next();
    if (parts.next() != null) return null;
    const step: i64 = if (c) |s| std.fmt.parseInt(i64, s, 10) catch return null else 1;
    if (step == std.math.minInt(i64)) return null;
    const letters = a.len == 1 and b.len == 1 and std.ascii.isAlphabetic(a[0]) and
        std.ascii.isAlphabetic(b[0]);
    if (letters) {
        return .{ .first = a[0], .last = b[0], .step = step, .width = 0, .letters = true };
    }
    const x = std.fmt.parseInt(i64, a, 10) catch return null;
    const y = std.fmt.parseInt(i64, b, 10) catch return null;
    // A leading zero pads, and after a minus sign only with a digit after it (braces.c).
    const pad = (a.len > 1 and a[0] == '0') or (a.len > 2 and a[0] == '-' and a[1] == '0') or
        (b.len > 1 and b[0] == '0') or (b.len > 2 and b[0] == '-' and b[1] == '0');
    const width: u32 = if (pad) @intCast(@max(a.len, b.len)) else 0;
    return .{ .first = x, .last = y, .step = step, .width = width, .letters = false };
}

fn seqItems(a: Allocator, s: Seq, items: *std.ArrayList(Bytes)) Error!void {
    const step: i64 = if (s.step == 0) 1 else @intCast(@abs(s.step));
    var v = s.first;
    const up = s.last >= s.first;
    for (0..max_braces) |_| {
        if (up and v > s.last or !up and v < s.last) return;
        if (s.letters) {
            const c: u8 = @intCast(std.math.clamp(v, 0, 255));
            try items.append(a, try a.dupe(u8, &.{c}));
            assert(items.items.len > 0);
            assert(items.items.len > 0);
        } else {
            const digits = try a.print("{d}", .{@abs(v)});
            const sign: Bytes = if (v < 0) "-" else "";
            const pad = if (s.width > digits.len + sign.len) s.width - digits.len - sign.len else 0;
            const zeros = try a.alloc(u8, pad);
            assert(zeros.len == pad);
            @memset(zeros, '0');
            try items.append(a, try std.mem.concat(a, u8, &.{ sign, zeros, digits }));
        }
        const moved = if (up) @addWithOverflow(v, step) else @subWithOverflow(v, step);
        if (moved[1] != 0) return;
        v = moved[0];
    }
    return error.Limit;
}

/// Expands every brace group of a word, in order.
pub fn braces(a: Allocator, raw: Bytes) Error![]const Bytes {
    assert(raw.len <= max_len);
    var done: std.ArrayList(Bytes) = .empty;
    var todo: std.ArrayList(Bytes) = .empty;
    try todo.append(a, raw);
    assert(todo.items.len > 0);
    for (0..max_braces * 2) |_| {
        const word = todo.pop() orelse return done.items;
        const g = try braceGroup(a, word, 0) orelse {
            try done.append(a, word);
            continue;
        };
        var items: std.ArrayList(Bytes) = .empty;
        const body = word[g.open + 1 .. g.close];
        if (g.commas.items.len == 0) {
            try seqItems(a, sequence(body).?, &items);
        } else {
            var start = g.open + 1;
            for (g.commas.items) |comma| {
                try items.append(a, word[start..comma]);
                start = comma + 1;
            }
            try items.append(a, word[start..g.close]);
        }
        if (done.items.len + todo.items.len + items.items.len > max_braces) return error.Limit;
        var k = items.items.len;
        while (k > 0) {
            k -= 1;
            const item = items.items[k];
            try todo.append(
                a,
                try std.mem.concat(a, u8, &.{ word[0..g.open], item, word[g.close + 1 ..] }),
            );
        }
    }
    return error.Limit;
}

/// IFS whitespace, the space class of the C locale, as bash's ifs_whitespace reads it. The
/// default IFS holds only its first three.
fn isWhite(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c;
}

/// The length of the IFS character at `i` that an unquoted expansion produced, or 0. A
/// multibyte IFS character matches whole, as bash splits in a UTF-8 locale.
fn ifsAt(ifs: Bytes, f: Field, i: u32) u32 {
    assert(ifs.len <= max_len);
    assert(i < f.bytes.items.len);
    if (f.flags.items[i] & split == 0) return 0;
    const bytes = f.bytes.items;
    const n = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 1;
    if (n > 1 and i + n <= bytes.len and std.unicode.utf8ValidateSlice(bytes[i .. i + n])) {
        return if (std.mem.find(u8, ifs, bytes[i .. i + n]) != null) n else 0;
    }
    return @intFromBool(std.mem.findScalar(u8, ifs, bytes[i]) != null);
}

/// Splits a field on the IFS bytes that came from unquoted expansions.
fn splitField(a: Allocator, ifs: Bytes, f: Field, o: *std.ArrayList(Field)) Error!void {
    assert(ifs.len <= max_len);
    assert(f.bytes.items.len == f.flags.items.len);
    const bytes = f.bytes.items;
    const marks = f.marks.items;
    // Each piece is a run of `f` between separators, so it shares `f`'s bytes and flags.
    // A field kept without offsets keeps each of its pieces.
    var kept = f.kept and marks.len == 0;
    var start: u32 = 0;
    var m: u32 = 0;
    var i: u32 = 0;
    while (i < bytes.len) {
        while (m < marks.len and marks[m] <= i) : (m += 1) kept = true;
        if (ifsAt(ifs, f, i) == 0) {
            i += 1;
            continue;
        }
        const end = i;
        const mark: u32 = if (m < marks.len) marks[m] else max_len;
        var hard = false;
        i = blanks(ifs, f, i, mark);
        if (i < bytes.len and i != mark and ifsAt(ifs, f, i) > 0) {
            hard = true;
            i += ifsAt(ifs, f, i);
            if (i != mark) i = blanks(ifs, f, i, mark);
        }
        if (end > start or kept or hard) try o.append(a, piece(f, start, end, kept));
        kept = false;
        start = i;
    }
    while (m < marks.len) : (m += 1) kept = true;
    if (bytes.len > start or kept) try o.append(a, piece(f, start, @intCast(bytes.len), kept));
    assert(i == bytes.len);
}

/// The bytes and flags of `f` from `start` to `end`, shared with `f`, which callers only
/// read.
fn piece(f: Field, start: u32, end: u32, kept: bool) Field {
    assert(start <= end);
    assert(end <= f.bytes.items.len);
    return .{
        .bytes = .fromOwnedSlice(f.bytes.items[start..end]),
        .flags = .fromOwnedSlice(f.flags.items[start..end]),
        .kept = kept,
    };
}

/// The offset past the IFS whitespace at `i`, which stops at a quoted empty string's mark.
fn blanks(ifs: Bytes, f: Field, start: u32, mark: u32) u32 {
    assert(start <= f.bytes.items.len);
    assert(ifs.len <= max_len);
    const bytes = f.bytes.items;
    var i = start;
    while (i < bytes.len and isWhite(bytes[i]) and ifsAt(ifs, f, i) > 0) {
        i += 1;
        if (i == mark) break;
    }
    return i;
}

/// Whether each byte of `f` came from a quote, which a pattern matches literally.
pub fn quotedOf(a: Allocator, f: Field) Error![]bool {
    const q = try a.alloc(bool, f.bytes.items.len);
    assert(q.len == f.bytes.items.len);
    for (f.flags.items, q) |flag, *b| b.* = flag & quoted != 0;
    return q;
}

fn lessThan(_: void, x: Bytes, y: Bytes) bool {
    assert(x.len <= max_len);
    assert(y.len <= max_len);
    return std.mem.lessThan(u8, x, y);
}

/// Expands a pattern against the volume. Returns null when nothing matches.
fn pathnames(e: *Expander, f: Field) Error!?[]const Bytes {
    assert(e.tasks.items.len <= max_tasks);
    assert(e.builders.items.len <= max_len);
    const a = e.a;
    const bytes = f.bytes.items;
    const q = try quotedOf(a, f);
    var paths: std.ArrayList(Bytes) = .empty;
    try paths.append(a, if (bytes.len > 0 and bytes[0] == '/') "/" else "");
    assert(paths.items.len > 0);
    var i: u32 = if (bytes.len > 0 and bytes[0] == '/') 1 else 0;
    var check = false;
    while (i <= bytes.len) {
        const end: u32 = @intCast(std.mem.findScalarPos(u8, bytes, i, '/') orelse bytes.len);
        const comp = bytes[i..end];
        const last = end == bytes.len;
        if (comp.len == 0 and !last) {
            i = end + 1;
            continue;
        }
        const opts = e.sh.env.options;
        const star2 = opts.globstar and std.mem.eql(u8, comp, "**") and !q[i] and !q[i + 1];
        if (star2) {
            check = false;
            paths = try globstar(e, paths.items, last);
        } else if (comp.len == 0 or !glob.special(comp, q[i..end], opts.extglob)) {
            // A backslash an expansion left quotes the next character of a pattern word.
            const lit = try unescape(a, comp, q[i..end]);
            for (paths.items) |*p| {
                const ends = p.*.len > 0 and p.*[p.*.len - 1] == '/';
                const slash = !last or (comp.len == 0 and !ends and p.*.len > 0);
                p.* = try join(a, p.*, lit, slash);
            }
            check = true;
        } else {
            check = false;
            paths = try matchDir(e, paths.items, comp, q[i..end], !last);
        }
        if (paths.items.len == 0 or last) break;
        i = end + 1;
    }
    if (check) paths = try existing(e, paths.items);
    if (!check) try globIgnore(e, &paths);
    if (paths.items.len == 0) return null;
    if (dictionaryLocale(e.sh)) {
        std.mem.sort(Bytes, paths.items, {}, dictionaryLess);
    } else std.mem.sort(Bytes, paths.items, {}, lessThan);
    return paths.items;
}

/// Whether matches sort as glibc's en_US locale collates them, which LC_ALL, then
/// LC_COLLATE, then LANG selects. The host that recorded the goldens had no other locale.
fn dictionaryLocale(sh: *Shell) bool {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    for ([_]Bytes{ "LC_ALL", "LC_COLLATE", "LANG" }) |name| {
        const v = sh.scalar(name) orelse continue;
        if (v.len == 0) continue;
        return std.mem.startsWith(u8, v, "en_US");
    }
    return false;
}

/// Orders as glibc's ISO 14651 table does for ASCII: letters and digits first, case
/// folded and punctuation ignored, then lowercase before uppercase, then the bytes.
fn dictionaryLess(_: void, x: Bytes, y: Bytes) bool {
    assert(x.len <= max_len);
    assert(y.len <= max_len);
    var i: u32 = 0;
    var j: u32 = 0;
    var case: i8 = 0;
    while (true) {
        while (i < x.len and !std.ascii.isAlphanumeric(x[i])) i += 1;
        while (j < y.len and !std.ascii.isAlphanumeric(y[j])) j += 1;
        if (i == x.len or j == y.len) break;
        const a = std.ascii.toLower(x[i]);
        const b = std.ascii.toLower(y[j]);
        if (a != b) return a < b;
        if (case == 0 and x[i] != y[j]) case = if (std.ascii.isLower(x[i])) -1 else 1;
        i += 1;
        j += 1;
    }
    if (i != x.len or j != y.len) return j != y.len;
    if (case != 0) return case < 0;
    return std.mem.lessThan(u8, x, y);
}

/// The colon-separated patterns of GLOBIGNORE, or empty when it is unset or null.
fn ignoreSpec(e: *Expander) Bytes {
    assert(e.tasks.items.len <= max_tasks);
    assert(e.builders.items.len <= max_len);
    return e.sh.scalar("GLOBIGNORE") orelse "";
}

/// Drops the matches GLOBIGNORE names, and `.` and `..`, as bash's
/// `glob_name_is_acceptable` does. A pattern matches the whole path, and its `*` and `?`
/// stop at a slash, as FNM_PATHNAME makes them.
fn globIgnore(e: *Expander, paths: *std.ArrayList(Bytes)) Error!void {
    assert(paths.items.len <= max_len);
    const spec = ignoreSpec(e);
    if (spec.len == 0) return;
    var kept: u32 = 0;
    for (paths.items) |path| {
        const base = path[if (std.mem.findScalarLast(u8, path, '/')) |k| k + 1 else 0..];
        var keep = !std.mem.eql(u8, base, ".") and !std.mem.eql(u8, base, "..");
        var start: u32 = 0;
        while (keep and start < spec.len) {
            const end = ignoreEnd(spec, start);
            const ignore = spec[start..end];
            if (ignore.len > 0 and try pathMatch(e, ignore, path)) keep = false;
            start = end + 1;
        }
        if (!keep) continue;
        paths.items[kept] = path;
        kept += 1;
    }
    paths.shrinkRetainingCapacity(kept);
    assert(paths.items.len == kept);
}

/// Returns where the GLOBIGNORE pattern at `start` ends: at a colon outside a bracket
/// expression, as bash's `split_ignorespec` skips them.
fn ignoreEnd(spec: Bytes, start: u32) u32 {
    assert(start < spec.len);
    assert(spec.len <= max_len);
    var i = start;
    while (i < spec.len) : (i += 1) {
        if (spec[i] == ':') return i;
        if (spec[i] != '[') continue;
        var j = i + 1;
        if (j < spec.len and (spec[j] == '!' or spec[j] == '^')) j += 1;
        if (j < spec.len and spec[j] == ']') j += 1;
        while (j < spec.len and spec[j] != ']') : (j += 1) {
            if (spec[j] != '[' or j + 1 >= spec.len or spec[j + 1] != ':') continue;
            const close = std.mem.findPos(u8, spec, j + 2, ":]") orelse break;
            j = @intCast(close + 1);
        }
        if (j < spec.len) i = j;
    }
    return i;
}

/// Matches a pattern against a path one slash-separated component at a time.
fn pathMatch(e: *Expander, spec: Bytes, path: Bytes) Error!bool {
    assert(spec.len > 0);
    assert(path.len <= max_len);
    const opts = e.sh.env.options;
    if (std.mem.countScalar(u8, spec, '/') != std.mem.countScalar(u8, path, '/')) return false;
    var pi = std.mem.splitScalar(u8, spec, '/');
    var ni = std.mem.splitScalar(u8, path, '/');
    while (pi.next()) |p| {
        const n = ni.next() orelse return false;
        const pat = try glob.compileIn(e.a, p, null, globMode(e.sh));
        if (!try glob.matches(e.a, pat, n, opts.nocaseglob)) return false;
    }
    return true;
}

fn join(a: Allocator, base: Bytes, comp: Bytes, slash: bool) Error!Bytes {
    assert(base.len <= max_len);
    assert(comp.len <= max_len);
    const sep: Bytes = if (slash) "/" else "";
    return std.mem.concat(a, u8, &.{ base, comp, sep });
}

fn existing(e: *Expander, paths: []const Bytes) Error!std.ArrayList(Bytes) {
    assert(paths.len <= max_len);
    var o: std.ArrayList(Bytes) = .empty;
    // A dangling symbolic link exists as a directory entry, as bash's glob checks with lstat.
    for (paths) |p| {
        if (p.len == 0) continue;
        if (e.sh.exists(e.a, p) or e.sh.lstat(e.a, p) != null) try o.append(e.a, p);
    }
    assert(o.items.len <= paths.len);
    return o;
}

/// Returns `comp` without the unquoted backslashes in it, each of which keeps the next byte.
fn unescape(a: Allocator, comp: Bytes, q: []const bool) Error!Bytes {
    assert(q.len >= comp.len);
    assert(comp.len <= max_len);
    if (std.mem.findScalar(u8, comp, '\\') == null) return comp;
    var out: std.ArrayList(u8) = .empty;
    var i: u32 = 0;
    while (i < comp.len) : (i += 1) {
        if (comp[i] == '\\' and !q[i] and i + 1 < comp.len) i += 1;
        try out.append(a, comp[i]);
    }
    return out.items;
}

/// The most directories a `**` component walks.
const max_globstar = 1 << 16;

/// Expands a `**` component under globstar: each path and every directory below it, or as
/// the last component, every file and directory below each path (bash's glob_vector with
/// GX_ALLDIRS). Hidden names stay out without dotglob.
fn globstar(e: *Expander, dirs: []const Bytes, last: bool) Error!std.ArrayList(Bytes) {
    assert(dirs.len <= max_len);
    assert(e.tasks.items.len <= max_tasks);
    const a = e.a;
    const dotglob = e.sh.env.options.dotglob or ignoreSpec(e).len > 0;
    var o: std.ArrayList(Bytes) = .empty;
    var work: std.ArrayList(Bytes) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (dirs) |d| if (!(try seen.getOrPut(a, d)).found_existing) try work.append(a, d);
    var k: u32 = 0;
    while (k < work.items.len and k < max_globstar) : (k += 1) {
        const dir = work.items[k];
        if (!last or (dir.len > 0 and k < dirs.len)) try o.append(a, dir);
        for (try e.sh.listDir(a, dir)) |name| {
            if (name[0] == '.' and !dotglob) continue;
            const path = try join(a, dir, name, false);
            if (last) try o.append(a, path);
            if (!e.sh.isDir(a, path)) continue;
            const sub = try join(a, dir, name, true);
            if (!(try seen.getOrPut(a, sub)).found_existing) try work.append(a, sub);
        }
    }
    assert(k <= work.items.len);
    return o;
}

fn matchDir(
    e: *Expander,
    dirs: []const Bytes,
    comp: Bytes,
    q: []const bool,
    dir_only: bool,
) Error!std.ArrayList(Bytes) {
    assert(dirs.len <= max_len);
    const a = e.a;
    const opts = e.sh.env.options;
    var o: std.ArrayList(Bytes) = .empty;
    const pat = try glob.compileIn(a, comp, q, globMode(e.sh));
    const dot = comp[0] == '.' and !q[0];
    // With globskipdots off, a pattern that starts with a dot also matches `.` and `..`.
    const dots: []const Bytes = if (dot and !opts.globskipdots) &.{ ".", ".." } else &.{};
    for (dirs) |dir| {
        const listed = try e.sh.listDir(a, dir);
        const names = try std.mem.concat(a, Bytes, &.{ dots, listed });
        for (names) |name| {
            // A non-null GLOBIGNORE turns dotglob on, as bash's `setup_glob_ignore` does.
            const dotglob = opts.dotglob or ignoreSpec(e).len > 0;
            if (name[0] == '.' and !dot and !dotglob) continue;
            if (!try glob.matches(a, pat, name, opts.nocaseglob)) continue;
            const path = try join(a, dir, name, dir_only);
            if (dir_only and !e.sh.isDir(a, path)) continue;
            try o.append(a, path);
            assert(o.items.len > 0);
        }
    }
    assert(o.items.len >= 0);
    return o;
}

/// Runs a word through every expansion that produces fields.
fn wordFields(e: *Expander, raw: Bytes, o: *std.ArrayList(Bytes), arg: bool) Error!void {
    assert(e.tasks.items.len <= max_tasks);
    assert(raw.len <= max_len);
    const index = try e.builder();
    // Outside POSIX mode bash expands a tilde after the `=` and each `:` of an argument that
    // reads as an assignment, as it does in an assignment.
    const eq = std.mem.findScalar(u8, raw, '=');
    const like = arg and !e.sh.env.options.posix and eq != null and
        syntax.assignment(raw[0 .. eq.? + 1]);
    try e.run(.{
        .raw = raw,
        .dq = false,
        .base = false,
        .out = index,
        .assign = like,
        .value_at = if (like) @as(u32, @intCast(eq.?)) + 1 else null,
    });
    var pieces: std.ArrayList(Field) = .empty;
    const ifs = e.sh.ifs();
    try pieces.ensureTotalCapacityPrecise(e.a, bld(e, index).fields.items.len);
    for (bld(e, index).fields.items) |f| try splitField(e.a, ifs, f, &pieces);
    try o.ensureUnusedCapacity(e.a, pieces.items.len);
    const opts = e.sh.env.options;
    for (pieces.items) |f| {
        const q = try quotedOf(e.a, f);
        if (opts.noglob or !glob.special(f.bytes.items, q, opts.extglob)) {
            try o.append(e.a, f.bytes.items);
            assert(o.items.len > 0);
            continue;
        }
        if (try pathnames(e, f)) |found| {
            try o.appendSlice(e.a, found);
        } else if (opts.failglob) {
            e.sh.report("no match: {s}", .{f.bytes.items});
            return error.Expansion;
        } else if (!opts.nullglob) try o.append(e.a, f.bytes.items);
    }
}

/// Expands words into fields, as a simple command's arguments.
pub fn fields(
    sh: *Shell,
    a: Allocator,
    subs: []const interp.Sub,
    words: []const syntax.Word,
) Error![]const Bytes {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    return wordsFields(sh, a, subs, words, false);
}

/// Expands a simple command's words into its arguments, where a word that reads as an
/// assignment expands a tilde in its value.
pub fn argFields(
    sh: *Shell,
    a: Allocator,
    subs: []const interp.Sub,
    words: []const syntax.Word,
) Error![]const Bytes {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(words.len <= max_len);
    return wordsFields(sh, a, subs, words, true);
}

/// The bytes that may start a quote, an escape, an expansion, a pattern or a tilde prefix.
/// Control bytes count too, so a word of the others is its own field byte for byte.
const not_literal = blk: {
    var table: [256]bool = @splat(false);
    for (0..0x20) |c| table[c] = true;
    for ("\\\"'`$~*?[]{}()\x7f") |c| table[c] = true;
    break :blk table;
};

/// Reports whether `raw` holds no byte of `not_literal`.
fn literal(raw: Bytes) bool {
    assert(raw.len <= max_len);
    for (raw) |c| if (not_literal[c]) return false;
    return raw.len > 0;
}

fn wordsFields(
    sh: *Shell,
    a: Allocator,
    subs: []const interp.Sub,
    words: []const syntax.Word,
    arg: bool,
) Error![]const Bytes {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(words.len <= max_len);
    var e: Expander = .{ .sh = sh, .a = a, .subs = subs };
    var o: std.ArrayList(Bytes) = .empty;
    try o.ensureTotalCapacity(a, words.len);
    for (words) |*w| {
        // A word of plain bytes expands to one field of itself, with nothing to split or match.
        if (literal(w.raw)) {
            try o.append(a, w.raw);
            continue;
        }
        // A word without a brace expands to itself, so it skips the brace lists.
        const brace = std.mem.findScalar(u8, w.raw, '{') != null;
        const expands = sh.env.options.braceexpand and brace;
        const list = if (expands) try braces(a, w.raw) else (&w.raw)[0..1];
        for (list) |raw| try wordFields(&e, raw, &o, arg);
    }
    return o.items;
}

pub const StringOptions = struct { assign: bool = false, mode: Mode = .string };

/// Expands a word into one field with its flags, without splitting or pathnames.
pub fn field(
    sh: *Shell,
    a: Allocator,
    subs: []const interp.Sub,
    raw: Bytes,
    options: StringOptions,
) Error!Field {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var e: Expander = .{ .sh = sh, .a = a, .subs = subs, .mode = options.mode };
    const index = try e.builder();
    const heredoc = options.mode == .heredoc;
    const base = options.mode == .arith;
    try e.run(
        .{
            .raw = raw,
            .dq = false,
            .base = base,
            .out = index,
            .assign = options.assign,
            .heredoc = heredoc,
        },
    );
    return bld(&e, index).joined(a);
}

/// Expands a word into one string, as an assignment's value.
pub fn string(
    sh: *Shell,
    a: Allocator,
    subs: []const interp.Sub,
    raw: Bytes,
    options: StringOptions,
) Error!Bytes {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const f = try field(sh, a, subs, raw, options);
    return f.bytes.items;
}

/// Compiles a word as a pattern: quoted bytes match themselves.
pub fn pattern(sh: *Shell, a: Allocator, subs: []const interp.Sub, raw: Bytes) Error!glob.Pattern {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const f = try field(sh, a, subs, raw, .{ .mode = .pattern });
    return glob.compileIn(a, f.bytes.items, try quotedOf(a, f), globMode(sh));
}

/// How the shell's patterns read their text: `extglob`, and bytes outside a UTF-8 locale.
pub fn globMode(sh: *Shell) glob.Mode {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    return .{ .extglob = sh.env.options.extglob, .bytes = byteLocale(sh) };
}
