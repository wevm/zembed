//! Awk's input and output: records from the operands and standard input, field splitting,
//! `getline` in its three forms, `print` and `printf` with their redirections, and the
//! commands that `system`, `cmd | getline` and `print | cmd` run. Follows gawk 5.3's
//! manual, "Reading Input Files" and "Printing Output".
//!
//! A command runs to its end in a nested shell on the same volume before its output is
//! read, as the shell has no concurrent processes. Output to a pipe collects until the
//! pipe closes, and then the command runs with it as standard input.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const interp = @import("../interp.zig");
const code = @import("code.zig");
const value = @import("value.zig");
const format = @import("format.zig");
const lex = @import("lex.zig");
const vmod = @import("vm.zig");
const Vm = vmod.Vm;
const Error = vmod.Error;
const Value = value.Value;
const slot = code.slot;

pub const Source = struct { data: Bytes = "", pos: u32 = 0 };

/// The main input: the next ARGV operand, the file being read, and whether any was.
pub const Input = struct { argi: u32 = 1, src: ?Source = null, any_file: bool = false };

pub const Stream = struct {
    kind: enum { read, write_file, pipe },
    src: Source = .{},
    buf: std.ArrayList(u8) = .empty,
    status: u8 = 0,
};

pub const SplitOptions = struct {
    fs: Bytes,
    paragraph: bool = false,
    /// Where `out` grows, when it outlives the record. Null selects the record's scratch.
    list: ?Allocator = null,
};

/// Splits `s` into fields as FS `fs` does: a single space splits on runs of blanks, an
/// empty FS into characters, another single character on itself, and a longer FS is a
/// regular expression. In paragraph mode a newline also separates.
pub fn split(vm: *Vm, out: *std.ArrayList(Bytes), s: Bytes, options: SplitOptions) Error!void {
    assert(s.len <= max_len);
    const fs = options.fs;
    const la = options.list orelse vm.a;
    if (std.mem.eql(u8, fs, " ")) return blanks(la, out, s);
    if (s.len == 0) return;
    assert(s.len != 0);
    if (fs.len == 0) {
        var i: u32 = 0;
        while (i < s.len) {
            const len = @min(std.unicode.utf8ByteSequenceLength(s[i]) catch 1, s.len - i);
            try out.append(la, s[i .. i + len]);
            i += len;
        }
        return;
    }
    if (fs.len == 1 and fs[0] != '\\') {
        var start: u32 = 0;
        for (s, 0..) |c, i| if (c == fs[0] or (options.paragraph and c == '\n')) {
            try out.append(la, s[start..i]);
            start = @intCast(i + 1);
        };
        try out.append(la, s[start..]);
        return;
    }
    const src = if (options.paragraph)
        try std.mem.concat(vm.a, u8, &.{ "(", fs, ")|\n" })
    else
        fs;
    const re = try vm.dynamicRegex(src);
    var start: u32 = 0;
    var from: u32 = 0;
    while (from <= s.len) {
        const m = try vm.find(re, s, from) orelse break;
        if (m.end == m.start) {
            from = m.start + 1;
            continue;
        }
        try out.append(la, s[start..m.start]);
        start = m.end;
        from = m.end;
    }
    try out.append(la, s[start..]);
    assert(out.items.len > 0);
}

fn blanks(la: Allocator, out: *std.ArrayList(Bytes), s: Bytes) Error!void {
    assert(s.len <= max_len);
    var i: u32 = 0;
    while (i < s.len) {
        while (i < s.len and isBlank(s[i])) i += 1;
        if (i >= s.len) break;
        const start = i;
        while (i < s.len and !isBlank(s[i])) i += 1;
        try out.append(la, s[start..i]);
    }
    assert(i <= s.len);
}

fn isBlank(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n';
}

/// Reads the next record of a source as RS separates it, and sets RT.
pub fn readRecord(vm: *Vm, src: *Source) Error!?Bytes {
    assert(vm.stack.items.len <= 1 << 20);
    assert(vm.frames.items.len <= vmod.max_depth);
    const rs = try vm.special(slot.rs);
    const data = src.data;
    if (rs.len == 0) return paragraph(vm, src);
    assert(rs.len != 0);
    if (src.pos >= data.len) return null;
    const rest = data[src.pos..];
    if (rs.len == 1) {
        const end = std.mem.findScalar(u8, rest, rs[0]) orelse {
            src.pos = @intCast(data.len);
            try vm.setGlobal(slot.rt, Value.str(""));
            return rest;
        };
        src.pos += @intCast(end + 1);
        try vm.setGlobal(slot.rt, Value.str(rs));
        return rest[0..end];
    }
    const re = try vm.dynamicRegex(rs);
    var from: u32 = src.pos;
    while (from <= data.len) {
        const m = try vm.find(re, data, from) orelse break;
        if (m.end == m.start) {
            from = m.start + 1;
            continue;
        }
        const rec = data[src.pos..m.start];
        src.pos = m.end;
        try vm.setGlobal(slot.rt, Value.str(data[m.start..m.end]));
        return rec;
    }
    src.pos = @intCast(data.len);
    try vm.setGlobal(slot.rt, Value.str(""));
    return rest;
}

fn paragraph(vm: *Vm, src: *Source) Error!?Bytes {
    assert(vm.stack.items.len <= 1 << 20);
    assert(vm.frames.items.len <= vmod.max_depth);
    const data = src.data;
    while (src.pos < data.len and data[src.pos] == '\n') src.pos += 1;
    if (src.pos >= data.len) return null;
    assert(src.pos < data.len);
    const start = src.pos;
    const end = std.mem.findPos(u8, data, start, "\n\n") orelse {
        var e = data.len;
        while (e > start and data[e - 1] == '\n') e -= 1;
        src.pos = @intCast(data.len);
        try vm.setGlobal(slot.rt, Value.str(data[e..]));
        return data[start..e];
    };
    var stop = end;
    while (stop < data.len and data[stop] == '\n') stop += 1;
    src.pos = @intCast(stop);
    try vm.setGlobal(slot.rt, Value.str(data[end..stop]));
    return data[start..end];
}

fn argvAt(vm: *Vm, i: u32) Error!?Bytes {
    assert(vm.stack.items.len <= 1 << 20);
    assert(vm.frames.items.len <= vmod.max_depth);
    const c = vm.globals[slot.argv];
    if (c != .arr) return null;
    const k = try vm.a.print("{d}", .{i});
    const v = c.arr.get(k) orelse return null;
    return try vm.toStr(v);
}

/// Applies a `name=value` operand or `-v` assignment. Returns false when `arg` is not one.
pub fn assignment(vm: *Vm, arg: Bytes) Error!bool {
    assert(vm.stack.items.len <= 1 << 20);
    assert(arg.len <= max_len);
    const eq = std.mem.findScalar(u8, arg, '=') orelse return false;
    const name = arg[0..eq];
    assert(name.len <= arg.len);
    if (name.len == 0 or !(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    var text: std.ArrayList(u8) = .empty;
    const raw = arg[eq + 1 ..];
    var i: u32 = 0;
    while (i < raw.len) {
        if (raw[i] == '\\' and i + 1 < raw.len) {
            i += 1 + try lex.escape(vm.a, &text, raw[i + 1 ..]);
            continue;
        }
        try text.append(vm.a, raw[i]);
        i += 1;
    }
    for (vm.p.globals, 0..) |g, k| if (std.mem.eql(u8, g, name)) {
        if (vm.globals[k] == .arr) return vm.fatal("cannot use array `{s}' as a scalar", .{name});
        try vm.setGlobal(@intCast(k), Value.input(text.items));
    };
    return true;
}

/// Reads the next record of the main input, opening operands in turn. Counts NR and FNR.
pub fn nextMain(vm: *Vm) Error!?Bytes {
    assert(vm.stack.items.len <= 1 << 20);
    assert(vm.frames.items.len <= vmod.max_depth);
    for (0..std.math.maxInt(u32)) |_| {
        if (vm.input.src) |*src| {
            if (try readRecord(vm, src)) |rec| {
                try bump(vm, slot.nr);
                try bump(vm, slot.fnr);
                return rec;
            }
            vm.input.src = null;
        }
        if (!try openNext(vm)) return null;
    }
    unreachable;
}

fn bump(vm: *Vm, s: u32) Error!void {
    assert(vm.stack.items.len <= 1 << 20);
    assert(vm.frames.items.len <= vmod.max_depth);
    const c = vm.globals[s];
    const n = if (c == .val) c.val.toNum() else 0;
    vm.globals[s] = .{ .val = Value.num(n + 1) };
}

/// Opens the next file operand. Returns false when the input has ended.
fn openNext(vm: *Vm) Error!bool {
    assert(vm.stack.items.len <= 1 << 20);
    assert(vm.frames.items.len <= vmod.max_depth);
    const argc = if (vm.globals[slot.argc] == .val) vm.globals[slot.argc].val.toNum() else 0;
    while (@as(f64, @floatFromInt(vm.input.argi)) < argc) {
        const i = vm.input.argi;
        vm.input.argi += 1;
        const arg = try argvAt(vm, i) orelse continue;
        if (arg.len == 0) continue;
        assert(arg.len != 0);
        if (try assignment(vm, arg)) continue;
        vm.input.any_file = true;
        const stdin = std.mem.eql(u8, arg, "-") or std.mem.eql(u8, arg, "/dev/stdin");
        const data = if (stdin) vm.sh.takeInput() else vm.sh.readPath(vm.keep, arg) catch |e| {
            const why = if (e == error.IsDirectory)
                "Is a directory"
            else
                "No such file or directory";
            const text = try vm.a.print(
                "awk: fatal: cannot open file `{s}' for reading: {s}\n",
                .{ arg, why },
            );
            vm.sh.write(2, text) catch {};
            vm.status = 2;
            return error.Fatal;
        };
        vm.input.src = .{ .data = data };
        try vm.setGlobal(slot.filename, Value.str(arg));
        vm.globals[slot.fnr] = .{ .val = Value.num(0) };
        return true;
    }
    if (vm.input.any_file) return false;
    vm.input.any_file = true;
    vm.input.src = .{ .data = vm.sh.takeInput() };
    return true;
}

pub fn getline(vm: *Vm, op: code.Op) Error!void {
    assert(vm.stack.items.len <= 1 << 20);
    assert(vm.frames.items.len <= vmod.max_depth);
    switch (op) {
        .getline_main => {
            const r = vm.pop();
            const rec = try nextMain(vm) orelse return vm.pushVal(Value.num(0));
            try deliver(vm, r, rec);
        },
        .getline_file => {
            const name = try vm.toStr(try vm.popVal());
            const r = vm.pop();
            const s = try openRead(vm, name, false) orelse return vm.pushVal(Value.num(-1));
            const rec = try readRecord(vm, &s.src) orelse return vm.pushVal(Value.num(0));
            try deliver(vm, r, rec);
        },
        .getline_cmd => {
            const r = vm.pop();
            const cmd = try vm.toStr(try vm.popVal());
            const s = try openRead(vm, cmd, true) orelse return vm.pushVal(Value.num(-1));
            const rec = try readRecord(vm, &s.src) orelse return vm.pushVal(Value.num(0));
            try bump(vm, slot.nr);
            try deliver(vm, r, rec);
        },
        else => unreachable,
    }
}

/// Stores a record that `getline` read in its variable, or in `$0`, and pushes 1.
fn deliver(vm: *Vm, r: vmod.Item, rec: Bytes) Error!void {
    assert(vm.stack.items.len <= 1 << 20);
    assert(rec.len <= max_len);
    if (r == .ref and r.ref != .none) {
        try vm.store(r.ref, Value.input(rec));
    } else try vm.setRecord(rec);
    try vm.pushVal(Value.num(1));
}

fn openRead(vm: *Vm, name: Bytes, command: bool) Error!?*Stream {
    assert(vm.stack.items.len <= 1 << 20);
    assert(name.len <= max_len);
    if (vm.streams.getPtr(name)) |s| return if (s.kind == .read) s else null;
    var s: Stream = .{ .kind = .read };
    if (command) {
        const r = try run(vm, name, "");
        vm.sh.write(2, r.err) catch {};
        s.src = .{ .data = r.out };
        s.status = r.status;
    } else {
        const data = vm.sh.readPath(vm.keep, name) catch return null;
        s.src = .{ .data = data };
    }
    try vm.streams.put(vm.keep, try vm.keep.dupe(u8, name), s);
    return vm.streams.getPtr(name).?;
}

const Ran = struct { out: Bytes, err: Bytes, status: u8 };

/// Runs a command line in a nested shell on the same volume, to its end.
pub fn run(vm: *Vm, cmd: Bytes, stdin: Bytes) Error!Ran {
    assert(cmd.len <= max_len);
    assert(stdin.len <= max_len);
    const r = vm.sh.runSync(vm.keep, cmd, stdin) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Limit => return error.Limit,
        else => return vm.fatal("cannot run command `{s}'", .{cmd}),
    };
    return .{ .out = r.stdout, .err = r.stderr, .status = r.status };
}

/// Runs `system(cmd)`: its output goes out in order with the program's own.
pub fn system(vm: *Vm, cmd: Bytes) Error!f64 {
    assert(vm.stack.items.len <= 1 << 20);
    assert(cmd.len <= max_len);
    const r = try run(vm, cmd, "");
    vm.sh.write(1, r.out) catch {};
    vm.sh.write(2, r.err) catch {};
    return @floatFromInt(r.status);
}

pub fn print(vm: *Vm, inst: code.Inst) Error!void {
    assert(vm.stack.items.len <= 1 << 20);
    const redirect: code.Redirect = @fromBackingInt(@intCast(inst.b));
    const dest = if (redirect == .none) "" else try vm.toStr(try vm.popVal());
    const n = inst.a;
    assert(vm.stack.items.len >= n);
    const items = vm.stack.items[vm.stack.items.len - n ..];
    assert(items.len <= vm.stack.items.len);
    if (inst.op == .printf) {
        const vals = try vm.a.alloc(Value, n);
        for (items, vals) |item, *v| v.* = try vm.deref(item);
        vm.stack.shrinkRetainingCapacity(vm.stack.items.len - n);
        const fmt = try vm.toStr(vals[0]);
        const conv = try vm.special(slot.convfmt);
        const text = try format.sprintf(vm.a, fmt, vals[1..], .{ .convfmt = conv });
        return emit(vm, redirect, dest, text);
    }
    // The line buffer keeps its capacity in `keep`, so a print allocates only to convert a
    // number. Each item converts as it is read, in the order the statement names them.
    const ofmt = try vm.special(slot.ofmt);
    const ofs = try vm.special(slot.ofs);
    const text = &vm.line;
    text.items.len = 0;
    if (n == 0) try text.appendSlice(vm.keep, vm.record);
    for (items, 0..) |item, k| {
        if (k > 0) try text.appendSlice(vm.keep, ofs);
        try text.appendSlice(vm.keep, try value.toStr(vm.a, try vm.deref(item), ofmt));
    }
    try text.appendSlice(vm.keep, try vm.special(slot.ors));
    vm.stack.shrinkRetainingCapacity(vm.stack.items.len - n);
    try emit(vm, redirect, dest, text.items);
}

fn emit(vm: *Vm, redirect: code.Redirect, dest: Bytes, text: Bytes) Error!void {
    assert(dest.len <= max_len);
    assert(text.len <= max_len);
    if (redirect == .none) return vm.sh.write(1, text) catch {};
    if (redirect == .pipe) {
        const g = try vm.streams.getOrPut(vm.keep, dest);
        if (!g.found_existing) {
            g.key_ptr.* = try vm.keep.dupe(u8, dest);
            g.value_ptr.* = .{ .kind = .pipe };
        }
        return g.value_ptr.buf.appendSlice(vm.keep, text);
    }
    const path = if (std.mem.eql(u8, dest, "-")) "/dev/stdout" else dest;
    const open = vm.streams.get(dest);
    const append = redirect == .append or (open != null and open.?.kind == .write_file);
    vm.sh.writePath(path, text, append) catch
        return vm.fatal("can't redirect to `{s}'", .{dest});
    if (open == null) try vm.streams.put(vm.keep, try vm.keep.dupe(u8, dest), .{ .kind = .write_file });
}

/// Closes a stream. Returns the status of a pipe's command, 0 for a file, -1 for no stream.
pub fn close(vm: *Vm, name: Bytes) Error!f64 {
    assert(vm.stack.items.len <= 1 << 20);
    assert(name.len <= max_len);
    const s = vm.streams.get(name) orelse return -1;
    _ = vm.streams.orderedRemove(name);
    return switch (s.kind) {
        .write_file => 0,
        .read => @floatFromInt(s.status),
        .pipe => blk: {
            const r = try run(vm, name, s.buf.items);
            vm.sh.write(1, r.out) catch {};
            vm.sh.write(2, r.err) catch {};
            break :blk @floatFromInt(r.status);
        },
    };
}

/// Closes every open stream at the program's end, so each pipe's command runs.
pub fn closeAll(vm: *Vm) Error!void {
    assert(vm.stack.items.len <= 1 << 20);
    for (0..vm.streams.count() + 1) |_| {
        if (vm.streams.count() == 0) return;
        _ = try close(vm, vm.streams.keys()[0]);
    }
    assert(vm.streams.count() == 0);
}
