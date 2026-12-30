//! The CSV reader's state machine and the writer's quoting behind `lib/_csv.py`, as CPython
//! 3.15's `Modules/_csv.c` runs them. The Python module keeps `Dialect`, the dialect registry,
//! `field_size_limit` and the argument checks, and hands each reader and writer a state list
//! that these natives read. The reader's `__next__` reads lines straight from a list or tuple
//! iterator, or from a text file's fast state (`nat_io.zig`), and parses each line in runs
//! between special characters. Any other source runs `_next_slow` in Python, which parses
//! each line here as well. Each call charges `n / 16 + 1` units of fuel for the `n` bytes it
//! reads or writes, as the machine's other bulk natives do.
const std = @import("std");
const assert = std.debug.assert;
const vm_mod = @import("vm.zig");
const heap_mod = @import("heap.zig");
const natives = @import("natives.zig");
const capi = @import("capi/capi.zig");
const object = @import("object.zig");
const coll = @import("coll.zig");
const text = @import("text.zig");
const num = @import("num.zig");
const ops = @import("ops.zig");
const nat_bin = @import("nat_bin.zig");
const nat_num = @import("nat_num.zig");
const nat_io = @import("nat_io.zig");
const slots = @import("slots.zig");

const Vm = vm_mod.Vm;
const Value = heap_mod.Value;
const Err = vm_mod.Err;
const Args = natives.Args;
const Entry = natives.Entry;
const Buf = text.Buf;
const I = ops.I;

fn native(comptime name: []const u8, comptime f: natives.Fn) Entry {
    comptime assert(std.mem.startsWith(u8, name, "csv_"));
    comptime assert(name.len > 4);
    return .{ .owner = .native, .name = name, .func = f, .kind = .function };
}

pub const entries = [_]Entry{
    .{ .owner = .native, .name = "csv_reader_next", .func = readerNext, .kind = .method },
    native("csv_parse_line", parseLine),
    native("csv_join", join),
};

/// The fields of a reader's state list, which `_csv.reader` builds.
const R = struct {
    /// The iterator of input lines.
    const src = 0;
    const line_num = 1;
    /// The dialect as a tuple of ints (`Dialect.of`).
    const dialect = 2;
    /// The fields of the record `_next_slow` reads, or None between records.
    const fields = 3;
    /// The text of the field that a record's next line continues.
    const field = 4;
    const state = 5;
    const unquoted = 6;
    /// The module's one-item list that holds the field size limit.
    const limit = 7;
    /// The module's `Error` class.
    const err = 8;
    /// The fast state list of the text file the source is, once `sourceOf` finds it.
    const file = 9;
    const count = 10;
};

/// The fields of a writer's state list, which `_csv.writer` builds.
const W = struct {
    const dialect = 0;
    const lineterminator = 1;
    const err = 2;
    const count = 3;
};

/// QUOTE_MINIMAL through QUOTE_NOTNULL, numbered as the csv module numbers them.
const Quoting = enum(u8) { minimal, all, nonnumeric, none, strings, notnull };

/// No character: an unset quote or escape character, which no code point equals.
const unset: u32 = 0x110000;
/// The end-of-line event that follows each line, which no code point equals.
const eol: u32 = 0x110001;

/// The reader's states, numbered as CPython numbers them.
const State = enum(u8) {
    start_record,
    start_field,
    escaped_char,
    in_field,
    in_quoted_field,
    escape_in_quoted_field,
    quote_in_quoted_field,
    eat_crnl,
    after_escaped_crnl,
};

const Dialect = struct {
    delimiter: u32,
    quotechar: u32,
    escapechar: u32,
    doublequote: bool,
    skipinitialspace: bool,
    strict: bool,
    quoting: Quoting,

    /// The dialect from the tuple `_csv._dialect_key` builds: delimiter, quotechar and
    /// escapechar as code points or -1, then doublequote, skipinitialspace, strict and quoting.
    /// A guest can replace the one a reader or writer keeps, so a damaged one is TypeError.
    fn of(vm: *Vm, v: Value) Err!Dialect {
        const bad = "bad csv dialect";
        if (!v.isRef() or vm.heap.kind(v.asRef()) != .tuple) return vm.typeError(bad, .{});
        const t = object.tupleItems(vm, v.asRef());
        if (t.len != 7) return vm.typeError(bad, .{});
        for (t) |x| if (!x.isSmall() or x.asSmall() > 0x10ffff) return vm.typeError(bad, .{});
        const cp = struct {
            fn f(x: Value) u32 {
                return if (x.asSmall() < 0) unset else @intCast(x.asSmall());
            }
        }.f;
        const quoting = t[6].asSmall();
        if (quoting < 0 or quoting > @backingInt(Quoting.notnull)) return vm.typeError(bad, .{});
        const q: u8 = @intCast(quoting);
        const unquotable = cp(t[1]) == unset and q != @backingInt(Quoting.none);
        if (cp(t[0]) == unset or unquotable) return vm.typeError(bad, .{});
        return .{
            .delimiter = cp(t[0]),
            .quotechar = cp(t[1]),
            .escapechar = cp(t[2]),
            .doublequote = t[3].asSmall() != 0,
            .skipinitialspace = t[4].asSmall() != 0,
            .strict = t[5].asSmall() != 0,
            .quoting = @fromBackingInt(q),
        };
    }

    /// Whether every special character is ASCII, so a byte past ASCII is never special.
    fn asciiSpecials(d: Dialect) bool {
        if (d.delimiter >= 0x80) return false;
        if (d.quotechar != unset and d.quotechar >= 0x80) return false;
        return d.escapechar == unset or d.escapechar < 0x80;
    }

    /// The quote character when it starts or ends a quoted field, else `unset`.
    fn quote(d: Dialect) u32 {
        return if (d.quoting == .none) unset else d.quotechar;
    }
};

/// One record being parsed: the dialect, the state machine and the record's fields.
const Parser = struct {
    vm: *Vm,
    d: Dialect,
    state: State = .start_record,
    unquoted: bool = false,
    field: Buf,
    /// The field's text while it is one slice of the line, which `field` copies only when
    /// a second piece follows. A line's bytes stay put until the next collection.
    run: ?[]const u8 = null,
    /// The code points of the field.
    chars: u64 = 0,
    fields: std.ArrayList(Value) = .empty,
    limit: i64,
    err: Value,
    small: [32]Value = undefined,

    fn init(p: *Parser) void {
        p.fields = .initBuffer(&p.small);
        assert(p.fields.capacity == p.small.len);
        assert(p.chars == 0);
    }

    fn deinit(p: *Parser) void {
        p.field.deinit();
        if (p.fields.items.ptr != &p.small) p.fields.deinit(p.vm.gpa);
    }

    /// Appends `bytes`, which hold `n` code points, to the field, refusing a field that
    /// would pass the limit, as CPython checks the limit before each character.
    fn add(p: *Parser, bytes: []const u8, n: u64) Err!void {
        assert(n <= bytes.len);
        if (n == 0) return;
        if (@as(i128, p.chars) + n > p.limit) {
            const msg = "field larger than field limit ({d})";
            return nat_bin.raiseInFmt(p.vm, p.err, msg, .{p.limit});
        }
        if (p.chars == 0) {
            assert(p.run == null);
            p.run = bytes;
            p.chars = n;
            return;
        }
        try p.spill();
        try p.field.add(bytes);
        p.chars += n;
    }

    /// Copies the field's slice into `field`, before a second piece joins it.
    fn spill(p: *Parser) Err!void {
        const r = p.run orelse return;
        assert(p.field.items().len == 0);
        try p.field.add(r);
        p.run = null;
    }

    fn addCp(p: *Parser, c: u32) Err!void {
        assert(c < unset);
        var tmp: [4]u8 = undefined;
        const bytes = tmp[0..text.encodeCp(@intCast(c), &tmp)];
        // The bytes live on this stack, so they join `field` at once.
        if (@as(i128, p.chars) + 1 > p.limit) return p.add(bytes, 1);
        try p.spill();
        try p.field.add(bytes);
        p.chars += 1;
    }

    /// The field's text so far.
    fn sofar(p: *const Parser) []const u8 {
        return p.run orelse p.field.items();
    }

    /// Ends the field: None for an empty unquoted field under QUOTE_NOTNULL or QUOTE_STRINGS,
    /// a float for a non-empty unquoted one under QUOTE_NONNUMERIC or QUOTE_STRINGS, else
    /// its text.
    fn save(p: *Parser) Err!void {
        const q = p.d.quoting;
        const v: Value = if (p.unquoted and p.chars == 0 and (q == .notnull or q == .strings))
            .none
        else blk: {
            const s = try text.newStrChars(p.vm, p.sofar(), @intCast(p.chars));
            const numeric = q == .nonnumeric or q == .strings;
            const convert = p.unquoted and p.chars != 0 and numeric;
            break :blk if (convert) try nat_num.floatFromText(p.vm, s) else s;
        };
        if (p.fields.items.len == p.fields.capacity) try growValues(p.vm, &p.fields, &p.small);
        p.fields.appendAssumeCapacity(v);
        p.field.list.clearRetainingCapacity();
        p.run = null;
        p.chars = 0;
        assert(p.fields.items.len > 0);
        assert(p.field.items().len == 0);
    }

    /// Ends the line or record at a line break or the end-of-line event.
    fn endLine(p: *Parser, c: u32) Err!void {
        assert(c == '\n' or c == '\r' or c == eol);
        try p.save();
        p.state = if (c == eol) .start_record else .eat_crnl;
    }

    /// CPython's `parse_process_char` for one code point `c`, whose bytes are `bytes`, or
    /// the end-of-line event.
    fn char(p: *Parser, c: u32, bytes: []const u8) Err!void {
        assert(c == eol or bytes.len > 0);
        const d = p.d;
        const brk = c == '\n' or c == '\r' or c == eol;
        if (p.state == .start_record) {
            if (c == eol) return;
            if (c == '\n' or c == '\r') {
                p.state = .eat_crnl;
                return;
            }
            p.state = .start_field;
        }
        if (p.state == .after_escaped_crnl) {
            if (c == eol) return;
            p.state = .in_field;
        }
        switch (p.state) {
            .start_record, .after_escaped_crnl => unreachable,
            .start_field => try p.startField(c, bytes),
            .escaped_char => try p.escaped(c, bytes),
            .in_field => if (brk) try p.endLine(c) else if (c == d.escapechar) {
                p.state = .escaped_char;
            } else if (c == d.delimiter) {
                try p.save();
                p.state = .start_field;
            } else try p.add(bytes, 1),
            .in_quoted_field => if (c == eol) {} else if (c == d.escapechar) {
                p.state = .escape_in_quoted_field;
            } else if (c == d.quote()) {
                p.state = if (d.doublequote) .quote_in_quoted_field else .in_field;
            } else try p.add(bytes, 1),
            .escape_in_quoted_field => {
                if (c == eol) try p.addCp('\n') else try p.add(bytes, 1);
                p.state = .in_quoted_field;
            },
            .quote_in_quoted_field => try p.quoteInQuoted(c, bytes),
            .eat_crnl => if (c == eol) {
                p.state = .start_record;
            } else if (!brk) {
                return nat_bin.raiseIn(p.vm, p.err, "new-line character seen in unquoted " ++
                    "field - do you need to open the file with newline=''?");
            },
        }
    }

    fn startField(p: *Parser, c: u32, bytes: []const u8) Err!void {
        const d = p.d;
        p.unquoted = true;
        if (c == '\n' or c == '\r' or c == eol) {
            try p.endLine(c);
        } else if (c == d.quote()) {
            p.unquoted = false;
            p.state = .in_quoted_field;
        } else if (c == d.escapechar) {
            p.state = .escaped_char;
        } else if (c == ' ' and d.skipinitialspace) {} else if (c == d.delimiter) {
            try p.save();
        } else {
            try p.add(bytes, 1);
            p.state = .in_field;
        }
        assert(p.state != .start_record or c == eol);
    }

    fn escaped(p: *Parser, c: u32, bytes: []const u8) Err!void {
        assert(p.state == .escaped_char);
        if (c == '\n' or c == '\r') {
            try p.add(bytes, 1);
            p.state = .after_escaped_crnl;
            return;
        }
        if (c == eol) try p.addCp('\n') else try p.add(bytes, 1);
        p.state = .in_field;
    }

    fn quoteInQuoted(p: *Parser, c: u32, bytes: []const u8) Err!void {
        const d = p.d;
        assert(p.state == .quote_in_quoted_field);
        if (c == d.quote()) {
            try p.add(bytes, 1);
            p.state = .in_quoted_field;
        } else if (c == d.delimiter) {
            try p.save();
            p.state = .start_field;
        } else if (c == '\n' or c == '\r' or c == eol) {
            try p.endLine(c);
        } else if (!d.strict) {
            try p.add(bytes, 1);
            p.state = .in_field;
        } else {
            var b = Buf.init(p.vm);
            defer b.deinit();
            try b.add("'");
            try b.cp(@intCast(d.delimiter));
            try b.add("' expected after '");
            try b.cp(@intCast(d.quotechar));
            try b.add("'");
            return nat_bin.raiseIn(p.vm, p.err, b.items());
        }
    }

    /// Feeds one line: its characters, then the end-of-line event. Runs of characters that
    /// no state reads as special go to the field at once.
    fn line(p: *Parser, bytes: []const u8, newline: bool) Err!void {
        const fast = p.d.asciiSpecials();
        var i: usize = 0;
        while (i < bytes.len) {
            if (fast) {
                const stop = p.runEnd(bytes, i);
                if (stop > i) {
                    try p.add(bytes[i..stop], text.countChars(bytes[i..stop]));
                    i = stop;
                    if (i == bytes.len) break;
                }
            }
            const n = text.cpLen(bytes[i]);
            var j = i;
            const c: u32 = text.nextCp(bytes, &j);
            assert(j == i + n);
            try p.char(c, bytes[i..j]);
            i = j;
        }
        if (newline) try p.char('\n', "\n");
        try p.char(eol, "");
    }

    /// The end of the run at `i` that the current state adds to its field unread: none
    /// outside a field, every byte but the delimiter, escape character and line breaks in
    /// an unquoted field, and every byte but the quote and escape characters in a quoted one.
    fn runEnd(p: *Parser, bytes: []const u8, i: usize) usize {
        const d = p.d;
        assert(i < bytes.len);
        const esc: u8 = if (d.escapechar == unset) '\n' else @intCast(d.escapechar);
        return switch (p.state) {
            .in_field => scan(bytes, i, .{ @intCast(d.delimiter), esc, '\n', '\r' }),
            .in_quoted_field => blk: {
                const q: u8 = if (d.quote() == unset) esc else @intCast(d.quote());
                break :blk scan(bytes, i, .{ q, esc, q, esc });
            },
            else => i,
        };
    }
};

/// Doubles the room of `list`, which starts in the stack buffer `small` and moves to the
/// scratch allocator when it outgrows it.
fn growValues(vm: *Vm, list: *std.ArrayList(Value), small: []Value) Err!void {
    const want = list.capacity * 2;
    if (list.items.ptr == small.ptr) {
        var grown: std.ArrayList(Value) = .empty;
        grown.ensureTotalCapacity(vm.gpa, want) catch return vm.raiseMsg(.MemoryError, "");
        grown.appendSliceAssumeCapacity(list.items);
        list.* = grown;
    } else list.ensureTotalCapacity(vm.gpa, want) catch return vm.raiseMsg(.MemoryError, "");
    assert(list.capacity > list.items.len);
}

/// The first index at or after `from` that holds one of `stops`, or `hay.len`. Compares a
/// vector of bytes at a time and finishes the tail one byte at a time.
fn scan(hay: []const u8, from: usize, stops: [4]u8) usize {
    const n = std.simd.suggestVectorLength(u8) orelse 16;
    const V = @Vector(n, u8);
    var i = from;
    while (i + n <= hay.len) : (i += n) {
        const x: V = hay[i..][0..n].*;
        var hit = x == @as(V, @splat(stops[0]));
        inline for (stops[1..]) |s| {
            const m = x == @as(V, @splat(s));
            hit = @select(bool, hit, hit, m);
        }
        if (std.simd.firstTrue(hit)) |k| return i + k;
    }
    while (i < hay.len) : (i += 1) {
        const b = hay[i];
        if (b == stops[0] or b == stops[1] or b == stops[2] or b == stops[3]) return i;
    }
    assert(i == hay.len);
    return i;
}

/// Where the reader's `__next__` reads lines without Python: a list or tuple iterator, or a
/// text file's fast state. Reading advances only this copy, which `commit` stores, so a
/// call that stops for a collection runs again from the same line.
const Source = struct {
    kind: enum { seq, file },
    /// The iterator cell of a sequence.
    cell: u32 = 0,
    /// The state of a file.
    fs: nat_io.St = undefined,
    /// The index of the next item, or the offset of the next byte.
    pos: u32,
    /// Whether every byte of the file is ASCII.
    ascii: bool = false,
    /// The lines that count toward `line_num`.
    lines: u32 = 0,
    /// The bytes read, which the call's fuel counts.
    bytes: u64 = 0,
    ended: bool = false,
};

const Line = struct { bytes: []const u8, newline: bool };

const Taken = union(enum) {
    line: Line,
    not_str: Value,
    end,
};

/// The source the reader with state `st` reads without Python, or null. A file's state
/// list is kept in the reader's state, so later calls skip the lookup, and a file that
/// leaves its fast state marks the list, which sends the reader back to the lookup.
fn sourceOf(vm: *Vm, st: []Value) Err!?Source {
    if (st[R.file] != .none) {
        if (nat_io.stateOf(vm, st[R.file])) |fs| return fileSource(fs);
        st[R.file] = .none;
    }
    const v = st[R.src];
    if (!v.isRef()) return null;
    const off = v.asRef();
    if (vm.heap.kind(off) == .iterator) {
        const cls = object.classOf(vm, v);
        if (cls != vm.class(.list_iterator) and cls != vm.class(.tuple_iterator)) return null;
        const f = vm.heap.values(off);
        const pos: u32 = if (f[I.source] == .none) 0 else @intCast(f[I.index].asSmall());
        return .{ .kind = .seq, .cell = off, .pos = pos };
    }
    if (vm.heap.kind(off) != .instance) return null;
    const cls = object.classOf(vm, v);
    const m = try object.lookupClass(vm, cls, vm.name(.__next__)) orelse return null;
    if (!m.isRef() or vm.heap.kind(m.asRef()) != .native) return null;
    const index: u32 = @intCast(vm.heap.field(m.asRef(), 0).asSmall());
    if (capi.enabled and capi.isC(index)) return null;
    if (natives.all[index].func != &nat_io.textNext) return null;
    const list = try object.instanceGet(vm, v, vm.name(._fast)) orelse return null;
    const fs = nat_io.stateOf(vm, list) orelse return null;
    st[R.file] = list;
    return fileSource(fs);
}

fn fileSource(fs: nat_io.St) Source {
    assert(fs.items.len == nat_io.T.count);
    const pos = nat_io.field(fs, nat_io.T.pos);
    return .{ .kind = .file, .fs = fs, .pos = pos, .ascii = fs.ascii };
}

/// The next line of the source, which a file reads with its newline mode.
fn take(vm: *Vm, src: *Source) Err!Taken {
    switch (src.kind) {
        .seq => {
            const from = vm.heap.field(src.cell, I.source).*;
            if (from == .none) return .end;
            const items = (try coll.fastItems(vm, from)).?;
            if (src.pos >= items.len) return .end;
            const item = items[src.pos];
            src.pos += 1;
            if (!text.isStr(vm, item)) return .{ .not_str = item };
            return .{ .line = .{ .bytes = text.slice(vm, item), .newline = false } };
        },
        .file => {
            const data = src.fs.data;
            const mode = src.fs.mode;
            const l = nat_io.findLine(data, src.pos, mode) orelse return .end;
            assert(l.next > src.pos);
            assert(l.next <= data.len);
            src.pos = l.next;
            if (mode == .translate) {
                return .{ .line = .{ .bytes = data[l.start..l.end], .newline = l.next > l.end } };
            }
            return .{ .line = .{ .bytes = data[l.start..l.next], .newline = false } };
        },
    }
}

/// Stores what a `__next__` call read: the source's position and the reader's line count.
fn commit(vm: *Vm, st: []Value, src: Source) void {
    const items = st;
    assert(items.len == R.count);
    assert(items[R.line_num].isSmall());
    items[R.line_num] = Value.small(items[R.line_num].asSmall() + src.lines).?;
    switch (src.kind) {
        .seq => {
            if (vm.heap.field(src.cell, I.source).* == .none) return;
            vm.heap.field(src.cell, I.index).* = Value.small(src.pos).?;
            if (src.ended) vm.heap.field(src.cell, I.source).* = .none;
        },
        .file => {
            nat_io.advance(src.fs, src.pos);
            nat_io.setField(src.fs, nat_io.T.iterating, @intFromBool(!src.ended));
        },
    }
}

/// The reader's state list, which `_csv.reader` stores as `_st`.
fn stateOf(vm: *Vm, self: Value) Err![]Value {
    const bad = "bad csv reader";
    if (!self.isRef()) return vm.typeError(bad, .{});
    if (vm.heap.kind(self.asRef()) != .instance) return vm.typeError(bad, .{});
    // `_st` is the first slot of `Reader`, so it holds the first slot cell, after the dict cell.
    if (slots.slotCount(vm, object.classOf(vm, self)) == 0) return vm.typeError(bad, .{});
    const cells = vm.heap.values(self.asRef());
    assert(cells.len > 1);
    return stateItems(vm, cells[1]);
}

fn stateItems(vm: *Vm, st: Value) Err![]Value {
    if (!st.isRef()) return vm.typeError("bad csv reader", .{});
    if (vm.heap.kind(st.asRef()) != .list) return vm.typeError("bad csv reader", .{});
    if (coll.listLen(vm, st.asRef()) != R.count) return vm.typeError("bad csv reader", .{});
    const items = coll.listItems(vm, st.asRef());
    assert(items.len == R.count);
    // A guest can write any value into the list, so each field a reader relies on is checked.
    const lines = items[R.line_num];
    if (!lines.isSmall() or lines.asSmall() < 0 or lines.asSmall() > max_lines) {
        return vm.typeError("bad csv reader", .{});
    }
    return items;
}

/// The most lines a reader counts, which leaves room for one record's lines.
const max_lines = 1 << 40;

fn limitOf(vm: *Vm, st: []Value) Err!i64 {
    const l = st[R.limit];
    if (!l.isRef() or vm.heap.kind(l.asRef()) != .list or coll.listLen(vm, l.asRef()) != 1) {
        return vm.typeError("bad csv reader", .{});
    }
    const limits = coll.listItems(vm, l.asRef());
    if (!num.isInt(vm, limits[0])) return vm.typeError("bad csv reader", .{});
    const negative = num.isNegative(vm, limits[0]);
    const far: i64 = if (negative) std.math.minInt(i64) else std.math.maxInt(i64);
    return num.toI64(vm, limits[0]) orelse far;
}

fn parser(vm: *Vm, st: []Value) Err!Parser {
    return .{
        .vm = vm,
        .d = try Dialect.of(vm, st[R.dialect]),
        .field = Buf.init(vm),
        .limit = try limitOf(vm, st),
        .err = st[R.err],
    };
}

/// `reader.__next__`: the next record, read from the source without Python where
/// `sourceOf` allows, or from `_next_slow` otherwise.
pub fn readerNext(vm: *Vm, a: Args) Err!Value {
    if (a.count() != 1) return vm.typeError("expected 0 arguments, got {d}", .{a.count() -| 1});
    const self = a.at(0);
    const st = try stateOf(vm, self);
    var src = try sourceOf(vm, st) orelse return nat_io.slowNext(vm, self);
    const record = readRecord(vm, st, &src) catch |err| {
        // CPython's reader keeps the lines it read before an error, as the source does.
        if (err == error.Raise) commit(vm, st, src);
        return err;
    };
    try vm.charge(src.bytes / 16 + 1);
    commit(vm, st, src);
    return record;
}

/// The next record: a first line that `simpleRecord` reads whole, or the state machine
/// over as many lines as the record takes.
fn readRecord(vm: *Vm, st: []Value, src: *Source) Err!Value {
    const first = try take(vm, src);
    const d = try Dialect.of(vm, st[R.dialect]);
    if (first == .line) {
        src.lines += 1;
        src.bytes += first.line.bytes.len;
        const limit = try limitOf(vm, st);
        if (try simpleRecord(vm, d, limit, first.line.bytes, src.ascii)) |record| return record;
    }
    var p = try parser(vm, st);
    p.init();
    defer p.deinit();
    var next = first;
    // The first line counted already, when `simpleRecord` saw it.
    var counted = first == .line;
    while (true) : ({
        next = try take(vm, src);
        counted = false;
    }) {
        switch (next) {
            .end => {
                src.ended = true;
                const empty = p.chars == 0 and p.state != .in_quoted_field;
                if (empty) return vm.raiseWith(.StopIteration, &.{});
                if (p.d.strict) return nat_bin.raiseIn(vm, p.err, "unexpected end of data");
                try p.save();
                break;
            },
            .not_str => |v| return nat_bin.raiseInFmt(vm, p.err, "iterator should return " ++
                "strings, not {s} (the file should be opened in text mode)", .{
                object.typeName(vm, v),
            }),
            .line => |l| {
                if (!counted) {
                    src.lines += 1;
                    src.bytes += l.bytes.len;
                }
                try p.line(l.bytes, l.newline);
                if (p.state == .start_record) break;
            },
        }
    }
    assert(p.state == .start_record or src.ended);
    return coll.newList(vm, p.fields.items);
}

/// The record of one line that needs no state machine: no quote character, escape
/// character or inner line break, ASCII special characters and no skipped spaces. Splits
/// it at the delimiter at once. Returns null for any other line, and for a field past the
/// limit, whose error the state machine raises.
fn simpleRecord(vm: *Vm, d: Dialect, limit: i64, line: []const u8, ascii: bool) Err!?Value {
    if (!d.asciiSpecials() or d.skipinitialspace) return null;
    var end = line.len;
    while (end > 0 and (line[end - 1] == '\n' or line[end - 1] == '\r')) end -= 1;
    const body = line[0..end];
    const q: u8 = if (d.quote() == unset) '\n' else @intCast(d.quote());
    const e: u8 = if (d.escapechar == unset) '\n' else @intCast(d.escapechar);
    if (scan(body, 0, .{ q, e, '\n', '\r' }) != end) return null;
    if (end == 0) return try coll.newList(vm, &.{});
    var small: [32]Value = undefined;
    var fields: std.ArrayList(Value) = .initBuffer(&small);
    defer if (fields.items.ptr != &small) fields.deinit(vm.gpa);
    assert(fields.capacity == small.len);
    const delim: u8 = @intCast(d.delimiter);
    var start: usize = 0;
    while (true) {
        const stop = nat_io.findEither(body, start, delim, delim) orelse body.len;
        const piece = body[start..stop];
        const chars: u64 = if (ascii) piece.len else text.countChars(piece);
        if (@as(i128, chars) > limit) return null;
        const v = try simpleField(vm, d.quoting, piece, ascii);
        if (fields.items.len == fields.capacity) try growValues(vm, &fields, &small);
        fields.appendAssumeCapacity(v);
        if (stop == body.len) break;
        start = stop + 1;
    }
    assert(fields.items.len > 0);
    return try coll.newList(vm, fields.items);
}

/// An unquoted field: None when empty under QUOTE_NOTNULL or QUOTE_STRINGS, a float when
/// not empty under QUOTE_NONNUMERIC or QUOTE_STRINGS, else its text.
fn simpleField(vm: *Vm, q: Quoting, piece: []const u8, ascii: bool) Err!Value {
    if (piece.len == 0 and (q == .notnull or q == .strings)) return .none;
    const s = try text.newSub(vm, piece, ascii);
    if (piece.len != 0 and (q == .nonnumeric or q == .strings)) return nat_num.floatFromText(vm, s);
    return s;
}

/// `_native.csv_parse_line(st, line)`: feeds one line to the record that `_next_slow`
/// reads, or ends its last field when `line` is None. Returns whether the record ended.
fn parseLine(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "csv_parse_line", 2, 2);
    const st = try stateItems(vm, a.at(0));
    const line = a.at(1);
    const held = st[R.fields];
    const resumes = held.isRef() and vm.heap.kind(held.asRef()) == .list and
        text.isStr(vm, st[R.field]) and st[R.state].isSmall() and st[R.state].asSmall() >= 0 and
        st[R.state].asSmall() <= @backingInt(State.after_escaped_crnl);
    if (!resumes) return vm.typeError("bad csv reader", .{});
    if (line != .none and !text.isStr(vm, line)) return vm.typeError("bad csv line", .{});
    var p = try parser(vm, st);
    p.init();
    defer p.deinit();
    const items = st;
    p.state = @fromBackingInt(@as(u8, @intCast(items[R.state].asSmall())));
    p.unquoted = items[R.unquoted] == .true;
    for (coll.listItems(vm, items[R.fields].asRef())) |v| {
        if (p.fields.items.len == p.fields.capacity) try growValues(vm, &p.fields, &p.small);
        p.fields.appendAssumeCapacity(v);
    }
    const partial = text.slice(vm, items[R.field]);
    try p.field.add(partial);
    p.chars = text.countChars(partial);
    assert(p.chars <= partial.len);
    assert(p.run == null);
    if (line == .none) try p.save() else try p.line(text.slice(vm, line), false);
    const fields = try coll.newList(vm, p.fields.items);
    const field = try text.newStrChars(vm, p.sofar(), @intCast(p.chars));
    try vm.charge((if (line == .none) 0 else text.slice(vm, line).len) / 16 + 1);
    const out = st;
    out[R.fields] = fields;
    out[R.field] = field;
    out[R.state] = Value.small(@backingInt(p.state)).?;
    out[R.unquoted] = Value.boolean(p.unquoted);
    return Value.boolean(p.state == .start_record);
}

/// The text of one writer field: None, a string, or the digits of an int or a float.
const Text = struct { bytes: ?[]const u8, null_field: bool, number: bool, is_str: bool };

/// The text of `v`, or null for a value whose `str` or number check needs Python.
fn fieldText(vm: *Vm, v: Value, b: *Buf) Err!?Text {
    if (v == .none) return .{ .bytes = null, .null_field = true, .number = false, .is_str = false };
    if (text.isStr(vm, v)) {
        const bytes = text.slice(vm, v);
        return .{ .bytes = bytes, .null_field = false, .number = false, .is_str = true };
    }
    b.list.clearRetainingCapacity();
    const big = v.isRef() and vm.heap.kind(v.asRef()) == .bigint;
    if (v.isBool()) {
        try b.add(if (v == .true) "True" else "False");
    } else if (v.isSmall() or (big and object.classOf(vm, v) == vm.class(.int))) {
        if (num.isNegative(vm, v)) try b.add("-");
        try num.writeDecimal(vm, b, v);
    } else if (v.isFloat()) {
        try num.writeFloatRepr(b, v.asFloat());
    } else return null;
    assert(b.items().len > 0);
    return .{ .bytes = b.items(), .null_field = false, .number = true, .is_str = false };
}

/// `_native.csv_join(st, row, quoted)`: the record of the writer's dialect for the fields
/// of a list or tuple, with its line terminator. With `quoted` None the fields must be
/// strings, None, ints or floats, and each takes its quoting from the dialect's rule.
/// Otherwise `row` holds strings and None and `quoted` a flag for each. Returns
/// NotImplemented for a row that needs Python.
fn join(vm: *Vm, a: Args) Err!Value {
    try natives.arity(vm, a, "csv_join", 3, 3);
    const st = coll.listItems(vm, a.at(0).asRef());
    const row = a.at(1);
    const flags = a.at(2);
    const cls = object.classOf(vm, row);
    if (cls != vm.class(.list) and cls != vm.class(.tuple)) return .not_implemented;
    if (st.len != W.count or !text.isStr(vm, st[W.lineterminator])) {
        return vm.typeError("bad csv writer", .{});
    }
    const d = try Dialect.of(vm, st[W.dialect]);
    var w: Writer = .{
        .vm = vm,
        .d = d,
        .lt = text.slice(vm, st[W.lineterminator]),
        .err = st[W.err],
        .out = Buf.init(vm),
    };
    defer w.out.deinit();
    var tmp = Buf.init(vm);
    defer tmp.deinit();
    const items = (try coll.fastItems(vm, row)).?;
    if (flags != .none and coll.listLen(vm, flags.asRef()) != items.len) {
        return vm.typeError("bad csv writer", .{});
    }
    var null_field = false;
    for (items, 0..) |v, i| {
        const t = try fieldText(vm, v, &tmp) orelse return .not_implemented;
        const by_mode = switch (d.quoting) {
            .nonnumeric => !t.number,
            .all => true,
            .strings => t.is_str,
            .notnull => !t.null_field,
            .minimal, .none => false,
        };
        const quoted = if (flags != .none) coll.listItems(vm, flags.asRef())[i] == .true else by_mode;
        null_field = t.null_field;
        try w.field(t.bytes, quoted, i == 0);
    }
    if (items.len > 0 and w.out.items().len == 0) {
        const nullish = d.quoting == .strings or d.quoting == .notnull;
        if (d.quoting == .none or (null_field and nullish)) {
            return nat_bin.raiseIn(vm, w.err, "single empty field record must be quoted");
        }
        try w.field(null, true, true);
    }
    try w.out.add(w.lt);
    try vm.charge(w.out.items().len / 16 + 1);
    return w.out.toStr();
}

/// CPython's `join_append`: one field of a record, quoted or escaped as the dialect asks.
const Writer = struct {
    vm: *Vm,
    d: Dialect,
    lt: []const u8,
    err: Value,
    out: Buf,

    fn special(w: *const Writer, c: u32) bool {
        if (c == w.d.delimiter or c == w.d.escapechar or c == w.d.quotechar) return true;
        if (c == '\n' or c == '\r') return true;
        var i: usize = 0;
        while (i < w.lt.len) if (text.nextCp(w.lt, &i) == c) return true;
        return false;
    }

    fn field(w: *Writer, bytes: ?[]const u8, quoted_in: bool, first: bool) Err!void {
        const d = w.d;
        var quoted = quoted_in;
        const s = bytes orelse "";
        if (s.len == 0 and d.delimiter == ' ' and d.skipinitialspace) {
            const nullish = d.quoting == .strings or d.quoting == .notnull;
            if (d.quoting == .none or (bytes == null and nullish)) {
                return nat_bin.raiseIn(w.vm, w.err, "empty field must be quoted if delimiter " ++
                    "is a space and skipinitialspace is true");
            }
            quoted = true;
        }
        var body = Buf.init(w.vm);
        defer body.deinit();
        var i: usize = 0;
        while (i < s.len) {
            const start = i;
            const c: u32 = text.nextCp(s, &i);
            if (w.special(c)) {
                var escape = d.quoting == .none;
                if (!escape) {
                    if (c == d.quotechar) {
                        if (d.doublequote) try body.cp(@intCast(d.quotechar)) else escape = true;
                    } else if (c == d.escapechar) escape = true;
                    if (!escape) quoted = true;
                }
                if (escape) {
                    if (d.escapechar == unset) {
                        const msg = "need to escape, but no escapechar set";
                        return nat_bin.raiseIn(w.vm, w.err, msg);
                    }
                    try body.cp(@intCast(d.escapechar));
                }
            }
            try body.add(s[start..i]);
        }
        if (!first) try w.out.cp(@intCast(d.delimiter));
        if (quoted and d.quotechar == unset) {
            return w.vm.typeError("quotechar must be set if quoting enabled", .{});
        }
        if (quoted) try w.out.cp(@intCast(d.quotechar));
        try w.out.add(body.items());
        if (quoted) try w.out.cp(@intCast(d.quotechar));
        assert(!quoted or d.quotechar != unset);
    }
};
