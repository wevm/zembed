//! Awk's builtin functions, as gawk 5.3 defines them ("Built-in Functions" in the gawk
//! manual): strings, arithmetic, input and output, time, and gawk's bit and array
//! functions. Lengths and positions count UTF-8 characters, as gawk does in a UTF-8
//! locale.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const regex = @import("../regex.zig");
const clock = @import("../clock.zig");
const code = @import("code.zig");
const value = @import("value.zig");
const format = @import("format.zig");
const lex = @import("lex.zig");
const io = @import("io.zig");
const vmod = @import("vm.zig");
const Vm = vmod.Vm;
const Item = vmod.Item;
const Error = vmod.Error;
const Value = value.Value;
const slot = code.slot;

/// Runs builtin `index` on the `n` arguments on top of the stack and pushes its result.
pub fn builtin(vm: *Vm, index: u32, n: u32) Error!void {
    assert(vm.stack.items.len <= 1 << 20);
    assert(vm.stack.items.len >= n);
    const args = try vm.a.dupe(Item, vm.stack.items[vm.stack.items.len - n ..]);
    vm.stack.shrinkRetainingCapacity(vm.stack.items.len - n);
    const name = lex.builtins[index];
    const r = if (index <= code.fun.sprintf)
        try strings(vm, index, args)
    else if (index <= 18)
        try math(vm, name, args)
    else
        try others(vm, name, args);
    try vm.pushVal(r);
}

fn arg(vm: *Vm, args: []const Item, k: u32) Error!Value {
    assert(vm.stack.items.len <= 1 << 20);
    assert(args.len <= max_len);
    if (k >= args.len) return .{};
    return vm.deref(args[k]);
}

fn argStr(vm: *Vm, args: []const Item, k: u32) Error!Bytes {
    assert(vm.stack.items.len <= 1 << 20);
    assert(args.len <= max_len);
    return vm.toStr(try arg(vm, args, k));
}

fn argNum(vm: *Vm, args: []const Item, k: u32) Error!f64 {
    assert(vm.stack.items.len <= 1 << 20);
    assert(args.len <= max_len);
    return (try arg(vm, args, k)).toNum();
}

fn count(s: Bytes) u32 {
    assert(s.len <= max_len);
    return @intCast(std.unicode.utf8CountCodepoints(s) catch s.len);
}

/// The byte offset of character `k` in `s`.
fn offset(s: Bytes, k: u32) u32 {
    assert(s.len <= max_len);
    var i: u32 = 0;
    var c: u32 = 0;
    while (i < s.len and c < k) : (c += 1) {
        i = @min(i + (std.unicode.utf8ByteSequenceLength(s[i]) catch 1), s.len);
    }
    assert(i <= s.len);
    return i;
}

fn num(n: f64) Value {
    return Value.num(n);
}

fn strings(vm: *Vm, index: u32, args: []const Item) Error!Value {
    assert(vm.stack.items.len <= 1 << 20);
    assert(args.len <= max_len);
    switch (index) {
        code.fun.length => {
            if (args.len == 0) return num(@floatFromInt(count(vm.record)));
            assert(args.len != 0);
            if (vm.arrayIf(args[0])) |arr| return num(@floatFromInt(arr.count()));
            return num(@floatFromInt(count(try argStr(vm, args, 0))));
        },
        code.fun.substr => return Value.str(try substr(vm, args)),
        code.fun.index => {
            const s = try argStr(vm, args, 0);
            const t = try argStr(vm, args, 1);
            const at = std.mem.find(u8, s, t) orelse return num(0);
            return num(@floatFromInt(count(s[0..at]) + 1));
        },
        code.fun.split => return splitFn(vm, args),
        code.fun.sub, code.fun.gsub => return substitute(vm, args, index == code.fun.gsub),
        code.fun.match => return matchFn(vm, args),
        code.fun.sprintf => {
            if (args.len == 0) return vm.fatal("sprintf: no arguments", .{});
            const vals = try vm.a.alloc(Value, args.len - 1);
            for (vals, 1..) |*v, k| v.* = try vm.deref(args[k]);
            const conv = try vm.special(slot.convfmt);
            const fmt = try argStr(vm, args, 0);
            return Value.str(try format.sprintf(vm.a, fmt, vals, .{ .convfmt = conv }));
        },
        else => unreachable,
    }
}

fn substr(vm: *Vm, args: []const Item) Error!Bytes {
    assert(args.len <= max_len);
    const s = try argStr(vm, args, 0);
    const len: f64 = @floatFromInt(count(s));
    const m = roundEven(try argNum(vm, args, 1));
    var end: f64 = len + 1;
    if (args.len > 2) {
        const n = try argNum(vm, args, 2);
        if (std.math.isNan(n)) return "";
        end = m + roundEven(n);
    }
    // A start before the string clips to its first character and keeps the length, as
    // the gawk 5.3 goldens show.
    const start = @max(m, 1);
    if (m < 1 and args.len > 2) end = start + roundEven(try argNum(vm, args, 2));
    end = @min(end, len + 1);
    if (!(end > start)) return "";
    const lo = offset(s, @intFromFloat(start - 1));
    const hi = offset(s, @intFromFloat(end - 1));
    assert(lo <= hi);
    return s[lo..hi];
}

/// Rounds half to even, as gawk's double_to_int with the default rounding does.
fn roundEven(x: f64) f64 {
    if (std.math.isNan(x) or std.math.isInf(x)) return x;
    const r = @round(x);
    if (@abs(x - @trunc(x)) == 0.5 and @rem(r, 2) != 0) return r - std.math.sign(x);
    return r;
}

fn splitFn(vm: *Vm, args: []const Item) Error!Value {
    assert(vm.stack.items.len <= 1 << 20);
    assert(args.len <= max_len);
    if (args.len < 2) return vm.fatal("split: requires at least two arguments", .{});
    const s = try argStr(vm, args, 0);
    const arr = try vm.arrayOf(args[1]);
    var parts: std.ArrayList(Bytes) = .empty;
    if (args.len > 2 and args[2] == .re) {
        try splitRegex(vm, &parts, s, try vm.staticRegex(args[2].re));
    } else {
        const fs = if (args.len > 2) try argStr(vm, args, 2) else try vm.special(slot.fs);
        try io.split(vm, &parts, s, .{ .fs = fs });
    }
    try fillSplit(vm, arr, parts.items);
    return num(@floatFromInt(parts.items.len));
}

/// The keys `split` stores without a copy.
const index_names = value.index_names;

/// Sets `arr` to `parts` under the keys 1 to n. An array that holds only an earlier split's
/// keys, in order, keeps its entries and overwrites their values, so a split per record
/// copies no keys and rehashes nothing.
fn fillSplit(vm: *Vm, arr: *vmod.Array, parts: []const Bytes) Error!void {
    assert(parts.len <= max_len);
    assert(arr.count() <= max_len);
    const keys = arr.keys();
    const reuse = keys.len < index_names.len and for (keys, 1..) |key, k| {
        if (key.ptr != index_names[k].ptr) break false;
    } else true;
    if (!reuse) arr.clearRetainingCapacity();
    const kept = @min(arr.count(), parts.len);
    for (arr.values()[0..kept], parts[0..kept]) |*entry, p| entry.* = try vm.persist(Value.input(p));
    if (arr.count() > parts.len) arr.shrinkRetainingCapacity(parts.len);
    for (parts[kept..], kept + 1..) |p, k| {
        if (k >= index_names.len) {
            try vm.putElem(arr, try vm.a.print("{d}", .{k}), Value.input(p));
            continue;
        }
        const g = try arr.getOrPut(vm.keep, index_names[k]);
        assert(!g.found_existing);
        g.key_ptr.* = index_names[k];
        g.value_ptr.* = try vm.persist(Value.input(p));
    }
    assert(arr.count() == parts.len);
}

fn splitRegex(vm: *Vm, out: *std.ArrayList(Bytes), s: Bytes, re: regex.Regex) Error!void {
    assert(vm.stack.items.len <= 1 << 20);
    assert(s.len <= max_len);
    if (s.len == 0) return;
    assert(s.len != 0);
    var start: u32 = 0;
    var from: u32 = 0;
    while (from <= s.len) {
        const m = try vm.find(re, s, from) orelse break;
        if (m.end == m.start) {
            from = m.start + 1;
            continue;
        }
        try out.append(vm.a, s[start..m.start]);
        start = m.end;
        from = m.end;
    }
    try out.append(vm.a, s[start..]);
}

fn substitute(vm: *Vm, args: []const Item, global: bool) Error!Value {
    assert(vm.stack.items.len <= 1 << 20);
    assert(args.len <= max_len);
    if (args.len < 3) return vm.fatal("sub: requires two or three arguments", .{});
    const re = try vm.regexOf(args[0]);
    const repl = try argStr(vm, args, 1);
    const target = args[2];
    const s = try vm.toStr(try vm.deref(target));
    var out: std.ArrayList(u8) = .empty;
    var n: u32 = 0;
    var pos: u32 = 0;
    var last_end: ?u32 = null;
    while (pos <= s.len) {
        const m = try vm.find(re, s, pos) orelse break;
        if (m.start == m.end and last_end != null and m.start == last_end.?) {
            if (m.start >= s.len) break;
            assert(m.start < s.len);
            try out.append(vm.a, s[m.start]);
            pos = m.start + 1;
            continue;
        }
        try out.appendSlice(vm.a, s[pos..m.start]);
        try replacement(vm.a, &out, repl, s[m.start..m.end]);
        n += 1;
        last_end = m.end;
        if (m.end == m.start) {
            if (m.start < s.len) try out.append(vm.a, s[m.start]);
            pos = m.start + 1;
        } else pos = m.end;
        if (!global) break;
    }
    if (n == 0) return num(0);
    if (pos < s.len) try out.appendSlice(vm.a, s[pos..]);
    if (target == .ref) try vm.store(target.ref, Value.str(out.items));
    return num(@floatFromInt(n));
}

/// Appends a `sub` replacement: `&` is the match, `\&` a literal `&`, `\\` a backslash.
fn replacement(a: Allocator, out: *std.ArrayList(u8), repl: Bytes, matched: Bytes) !void {
    assert(repl.len <= max_len);
    assert(matched.len <= max_len);
    var i: u32 = 0;
    while (i < repl.len) : (i += 1) {
        const c = repl[i];
        if (c == '\\' and i + 1 < repl.len and (repl[i + 1] == '&' or repl[i + 1] == '\\')) {
            i += 1;
            try out.append(a, repl[i]);
        } else if (c == '&') {
            try out.appendSlice(a, matched);
        } else try out.append(a, c);
    }
}

fn matchFn(vm: *Vm, args: []const Item) Error!Value {
    assert(vm.stack.items.len <= 1 << 20);
    assert(args.len <= max_len);
    if (args.len < 2) return vm.fatal("match: requires two arguments", .{});
    const s = try argStr(vm, args, 0);
    const re = try vm.regexOf(args[1]);
    const arr = if (args.len > 2) try vm.arrayOf(args[2]) else null;
    if (arr) |x| x.clearRetainingCapacity();
    const groups = try vm.findGroups(re, s, 0) orelse {
        try vm.setGlobal(slot.rstart, num(0));
        try vm.setGlobal(slot.rlength, num(-1));
        return num(0);
    };
    const m = groups[0].?;
    const start: f64 = @floatFromInt(count(s[0..m.start]) + 1);
    try vm.setGlobal(slot.rstart, num(start));
    try vm.setGlobal(slot.rlength, num(@floatFromInt(count(s[m.start..m.end]))));
    if (arr) |x| for (groups, 0..) |g, k| {
        const span = g orelse continue;
        const sep = try vm.special(slot.subsep);
        const at: f64 = @floatFromInt(count(s[0..span.start]) + 1);
        const len: f64 = @floatFromInt(count(s[span.start..span.end]));
        try vm.putElem(x, try vm.a.print("{d}", .{k}), Value.input(s[span.start..span.end]));
        try vm.putElem(x, try vm.a.print("{d}{s}start", .{ k, sep }), num(at));
        try vm.putElem(x, try vm.a.print("{d}{s}length", .{ k, sep }), num(len));
    };
    return num(start);
}

fn math(vm: *Vm, name: Bytes, args: []const Item) Error!Value {
    assert(name.len <= max_len);
    assert(args.len <= max_len);
    const eql = std.mem.eql;
    const x = try argNum(vm, args, 0);
    if (eql(u8, name, "sin")) return num(@sin(x));
    if (eql(u8, name, "cos")) return num(@cos(x));
    if (eql(u8, name, "atan2")) return num(std.math.atan2(x, try argNum(vm, args, 1)));
    if (eql(u8, name, "exp")) return num(@exp(x));
    if (eql(u8, name, "log")) return num(@log(x));
    if (eql(u8, name, "sqrt")) return num(@sqrt(x));
    if (eql(u8, name, "int")) return num(@trunc(x));
    if (eql(u8, name, "rand")) return num(rand(vm));
    if (eql(u8, name, "srand")) {
        const prev = vm.seed;
        vm.seed = if (args.len > 0) @trunc(x) else 0;
        vm.rand_state = @bitCast(@as(i64, @intFromFloat(std.math.clamp(vm.seed, -9e18, 9e18))));
        return num(prev);
    }
    if (eql(u8, name, "tolower") or eql(u8, name, "toupper")) {
        const s = try vm.a.dupe(u8, try argStr(vm, args, 0));
        const upper = name[2] == 'u';
        for (s) |*c| c.* = if (upper) std.ascii.toUpper(c.*) else std.ascii.toLower(c.*);
        return Value.str(s);
    }
    unreachable;
}

/// A uniform value in [0, 1) from a 64-bit linear congruential generator.
fn rand(vm: *Vm) f64 {
    assert(vm.stack.items.len <= 1 << 20);
    vm.rand_state = vm.rand_state *% 6364136223846793005 +% 1442695040888963407;
    const top: u64 = vm.rand_state >> 11;
    const r = @as(f64, @floatFromInt(top)) / 9007199254740992.0;
    assert(r < 1);
    return r;
}

fn others(vm: *Vm, name: Bytes, args: []const Item) Error!Value {
    assert(name.len <= max_len);
    assert(args.len <= max_len);
    const eql = std.mem.eql;
    if (eql(u8, name, "system")) return num(try io.system(vm, try argStr(vm, args, 0)));
    if (eql(u8, name, "close")) return num(try io.close(vm, try argStr(vm, args, 0)));
    if (eql(u8, name, "fflush")) return num(0);
    if (eql(u8, name, "systime")) {
        return num(@floatFromInt(@divFloor(vm.sh.clockNow(), std.time.ns_per_s)));
    }
    if (eql(u8, name, "strftime")) return strftime(vm, args);
    if (eql(u8, name, "mktime")) return mktime(vm, try argStr(vm, args, 0));
    if (eql(u8, name, "gensub")) return gensub(vm, args);
    if (eql(u8, name, "strtonum")) return num(strtonum(try argStr(vm, args, 0)));
    if (eql(u8, name, "asort") or eql(u8, name, "asorti")) return asort(vm, args, name.len == 6);
    if (eql(u8, name, "isarray")) {
        const is = args.len > 0 and vm.arrayIf(args[0]) != null;
        return num(@floatFromInt(@intFromBool(is)));
    }
    if (eql(u8, name, "typeof")) return Value.str(try typeOf(vm, args));
    return bits(vm, name, args);
}

fn bits(vm: *Vm, name: Bytes, args: []const Item) Error!Value {
    assert(name.len <= max_len);
    assert(args.len <= max_len);
    const eql = std.mem.eql;
    const x = toBits(try argNum(vm, args, 0));
    if (eql(u8, name, "compl")) return num(@floatFromInt(~x & ((1 << 53) - 1)));
    const y = toBits(try argNum(vm, args, 1));
    if (eql(u8, name, "lshift")) return num(@floatFromInt(x << @intCast(@min(y, 63))));
    if (eql(u8, name, "rshift")) return num(@floatFromInt(x >> @intCast(@min(y, 63))));
    // gawk parses these three with any count and refuses a short one when the call runs.
    if (args.len < 2) return vm.fatal("{s}: called with less than two arguments", .{name});
    var r = x;
    for (1..args.len) |k| {
        const v = toBits(try argNum(vm, args, @intCast(k)));
        if (eql(u8, name, "and")) r &= v else if (eql(u8, name, "or")) r |= v else r ^= v;
    }
    return num(@floatFromInt(r));
}

fn toBits(x: f64) u64 {
    if (!(x >= 0) or std.math.isInf(x)) return 0;
    return @intFromFloat(@min(@trunc(x), 1.8e19));
}

fn typeOf(vm: *Vm, args: []const Item) Error!Bytes {
    assert(vm.stack.items.len <= 1 << 20);
    assert(args.len <= max_len);
    if (args.len == 0) return "untyped";
    if (vm.arrayIf(args[0]) != null) return "array";
    if (args[0] == .re) return "regexp";
    const v = try vm.deref(args[0]);
    return switch (v.tag) {
        .uninit => if (args[0] == .ref and args[0].ref == .elem) "unassigned" else "untyped",
        .num => "number",
        .str => "string",
        .strnum => "strnum",
    };
}

fn strtonum(s: Bytes) f64 {
    assert(s.len <= max_len);
    const t = std.mem.trim(u8, s, " \t\n");
    assert(t.len <= s.len);
    if (t.len > 2 and t[0] == '0' and (t[1] == 'x' or t[1] == 'X')) {
        var end: u32 = 2;
        while (end < t.len and std.ascii.isHex(t[end])) end += 1;
        return @floatFromInt(std.fmt.parseInt(u64, t[2..end], 16) catch 0);
    }
    if (t.len > 1 and t[0] == '0' and std.ascii.isDigit(t[1])) {
        var end: u32 = 1;
        while (end < t.len and t[end] >= '0' and t[end] <= '7') end += 1;
        return @floatFromInt(std.fmt.parseInt(u64, t[1..end], 8) catch 0);
    }
    return lex.prefixNumber(t);
}

fn strftime(vm: *Vm, args: []const Item) Error!Value {
    assert(vm.stack.items.len <= 1 << 20);
    assert(args.len <= max_len);
    const fmt = if (args.len > 0) try argStr(vm, args, 0) else "%a %b %e %H:%M:%S %Z %Y";
    const t: i64 = if (args.len > 1) @intFromFloat(std.math.clamp(
        @trunc(try argNum(vm, args, 1)),
        -1e15,
        1e15,
    )) else @divFloor(vm.sh.clockNow(), std.time.ns_per_s);
    var out: std.ArrayList(u8) = .empty;
    try clock.strftime(vm.a, &out, fmt, t);
    return Value.str(out.items);
}

fn mktime(vm: *Vm, spec: Bytes) Error!Value {
    assert(vm.stack.items.len <= 1 << 20);
    assert(spec.len <= max_len);
    var parts: [6]i64 = .{ 0, 0, 0, 0, 0, 0 };
    var it = std.mem.tokenizeAny(u8, spec, " \t\n");
    var k: u32 = 0;
    while (it.next()) |w| : (k += 1) {
        if (k >= 6) break;
        // C's `struct tm` holds each part in an int, so gawk refuses a larger one too.
        parts[k] = std.fmt.parseInt(i32, w, 10) catch return num(-1);
    }
    if (k < 6) return num(-1);
    const days = daysFromCivil(parts[0], parts[1], parts[2]);
    const secs = days * 86400 + parts[3] * 3600 + parts[4] * 60 + parts[5];
    return num(@floatFromInt(secs));
}

/// Days since 1970-01-01 of a proleptic Gregorian date (Howard Hinnant's algorithm).
fn daysFromCivil(year: i64, month: i64, day: i64) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const m = @mod(month + 9, 12);
    const doy = @divFloor(153 * m + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

fn gensub(vm: *Vm, args: []const Item) Error!Value {
    assert(vm.stack.items.len <= 1 << 20);
    assert(args.len <= max_len);
    if (args.len < 3) return vm.fatal("gensub: requires three or four arguments", .{});
    const re = try vm.regexOf(args[0]);
    const repl = try argStr(vm, args, 1);
    const how = try argStr(vm, args, 2);
    const s = if (args.len > 3) try argStr(vm, args, 3) else vm.record;
    const global = how.len > 0 and (how[0] == 'g' or how[0] == 'G');
    // No text holds more matches than a u32 counts, so a larger count replaces none.
    const which: u32 = if (global) 0 else @intFromFloat(
        std.math.clamp(lex.prefixNumber(how), 1, max_len),
    );
    var out: std.ArrayList(u8) = .empty;
    var pos: u32 = 0;
    var seen: u32 = 0;
    while (pos <= s.len) {
        const groups = try vm.findGroups(re, s, pos) orelse break;
        const m = groups[0].?;
        seen += 1;
        try out.appendSlice(vm.a, s[pos..m.start]);
        if (global or seen == which) {
            try genReplace(vm.a, &out, repl, s, groups);
        } else try out.appendSlice(vm.a, s[m.start..m.end]);
        if (m.end == m.start) {
            if (m.start < s.len) try out.append(vm.a, s[m.start]);
            pos = m.start + 1;
        } else pos = m.end;
        if (!global and seen >= which) break;
    }
    if (pos < s.len) try out.appendSlice(vm.a, s[pos..]);
    return Value.str(out.items);
}

fn genReplace(
    a: Allocator,
    out: *std.ArrayList(u8),
    repl: Bytes,
    s: Bytes,
    groups: []const ?regex.Span,
) !void {
    assert(repl.len <= max_len);
    assert(s.len <= max_len);
    var i: u32 = 0;
    while (i < repl.len) : (i += 1) {
        const c = repl[i];
        if (c == '\\' and i + 1 < repl.len) {
            i += 1;
            const d = repl[i];
            if (std.ascii.isDigit(d)) {
                const k = d - '0';
                if (k < groups.len) if (groups[k]) |g| try out.appendSlice(a, s[g.start..g.end]);
            } else try out.append(a, d);
        } else if (c == '&') {
            const g = groups[0].?;
            try out.appendSlice(a, s[g.start..g.end]);
        } else try out.append(a, c);
    }
}

fn asort(vm: *Vm, args: []const Item, indices: bool) Error!Value {
    assert(vm.stack.items.len <= 1 << 20);
    assert(args.len <= max_len);
    if (args.len == 0) return vm.fatal("asort: requires an array", .{});
    const src = try vm.arrayOf(args[0]);
    const dst = if (args.len > 1) try vm.arrayOf(args[1]) else src;
    const vals = try vm.a.alloc(Value, src.count());
    for (vals, src.keys(), src.values()) |*v, k, x| v.* = if (indices) Value.str(k) else x;
    const Ctx = struct {
        vm: *Vm,
        fn less(ctx: @This(), p: Value, q: Value) bool {
            assert(p.s.len <= max_len);
            assert(q.s.len <= max_len);
            return order(ctx.vm, p, q) < 0;
        }
    };
    std.sort.block(Value, vals, Ctx{ .vm = vm }, Ctx.less);
    dst.clearRetainingCapacity();
    for (vals, 1..) |v, k| try vm.putElem(dst, try vm.a.print("{d}", .{k}), v);
    return num(@floatFromInt(vals.len));
}

/// Orders values as asort does: numbers before strings, numbers by value, strings bytewise.
fn order(vm: *Vm, p: Value, q: Value) i32 {
    assert(vm.stack.items.len <= 1 << 20);
    assert(vm.frames.items.len <= vmod.max_depth);
    const pn = p.tag == .num or p.tag == .strnum or p.tag == .uninit;
    const qn = q.tag == .num or q.tag == .strnum or q.tag == .uninit;
    if (pn and !qn) return -1;
    if (qn and !pn) return 1;
    // A NaN sorts after every other number, as gawk's `cmp_doubles` sorts it.
    const p_nan = pn and std.math.isNan(p.toNum());
    const q_nan = qn and std.math.isNan(q.toNum());
    if (p_nan or q_nan) return @as(i32, @intFromBool(p_nan)) - @intFromBool(q_nan);
    return value.compare(vm.a, p, q, "%.6g") catch 0;
}
