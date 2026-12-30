//! The `bind` builtin over readline's keymaps, as bash 5.3's builtins/bind.def drives
//! readline 8.3 (lib/readline/bind.c). The shell has no line editor, so `bind` warns that
//! line editing is off, as a non-interactive bash does, and keeps the keymaps only for
//! `bind` to list and change.
//!
//! A keymap is readline's: 256 keys and the ANYOTHERKEY slot, each unbound or bound to a
//! function, a macro, a shell command (`bind -x`) or another keymap. The defaults are bash
//! 5.3's `bind -p` output for the emacs, vi-insert and vi-command keymaps with an empty
//! INPUTRC. `init` fills the self-insert keys and do-lowercase-version first, so the texts
//! below leave them out.

const std = @import("std");
const assert = std.debug.assert;
const interp = @import("interp.zig");
const Shell = interp.Shell;
const Error = interp.Error;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const Kind = enum(u8) { none, func, macro, command, map };
const Entry = struct { kind: Kind = .none, value: u16 = 0 };
const any_key = 256;
const Map = [any_key + 1]Entry;

/// The most keymaps and macro or command strings one shell holds.
const max_maps = 512;
const max_strings = 4096;
/// The longest key sequence `bind` takes, in keys.
const max_keys = 64;

const emacs: u16 = 0;
const vi_insert: u16 = 1;
const vi_command: u16 = 2;
/// readline's _rl_null_function, which unbinding a keymap's own key leaves in place.
const null_func: u16 = std.math.maxInt(u16);

const function_count = blk: {
    @setEvalBranchQuota(100_000);
    break :blk std.mem.countScalar(u8, function_names, '\n') + 1;
};
const functions: [function_count]Bytes = blk: {
    @setEvalBranchQuota(100_000);
    var list: [function_count]Bytes = undefined;
    var it = std.mem.splitScalar(u8, function_names, '\n');
    for (&list) |*name| name.* = it.next().?;
    break :blk list;
};

const default_bools: u64 = blk: {
    var bits: u64 = 0;
    for (bools_on) |name| {
        for (bool_vars, 0..) |v, k| {
            if (std.mem.eql(u8, v, name)) bits |= @as(u64, 1) << k;
        }
    }
    break :blk bits;
};

/// The keymaps and variables of one shell.
pub const State = struct {
    maps: std.ArrayList(Map) = .empty,
    strings: std.ArrayList([]u8) = .empty,
    current: u16 = emacs,
    bools: u64 = default_bools,
    values: [string_vars.len]?[]u8 = @splat(null),

    pub fn deinit(s: *State, gpa: Allocator) void {
        assert(s.maps.items.len <= max_maps);
        assert(s.strings.items.len <= max_strings);
        for (s.strings.items) |text| gpa.free(text);
        s.strings.deinit(gpa);
        for (s.values) |v| if (v) |text| gpa.free(text);
        s.maps.deinit(gpa);
    }
};

/// The keymap names readline's rl_get_keymap_by_name takes, in its order.
const keymap_names = [_]Bytes{
    "emacs", "emacs-standard", "emacs-meta", "emacs-ctlx",
    "vi",    "vi-move",        "vi-command", "vi-insert",
};

fn keymapByName(s: *const State, name: Bytes) ?u16 {
    assert(s.maps.items.len >= 3);
    assert(name.len <= std.math.maxInt(u32));
    for (keymap_names, 0..) |k, i| {
        if (!std.ascii.eqlIgnoreCase(k, name)) continue;
        return switch (i) {
            0, 1 => emacs,
            2 => s.maps.items[emacs][0x1b].value,
            3 => s.maps.items[emacs][0x18].value,
            4, 5, 6 => vi_command,
            else => vi_insert,
        };
    }
    return null;
}

/// The name of a keymap, the first readline's table gives it.
fn keymapName(s: *const State, map: u16) Bytes {
    assert(s.maps.items.len >= 3);
    assert(map < s.maps.items.len);
    if (map == emacs) return "emacs";
    if (map == vi_command) return "vi";
    if (map == vi_insert) return "vi-insert";
    if (map == s.maps.items[emacs][0x1b].value) return "emacs-meta";
    if (map == s.maps.items[emacs][0x18].value) return "emacs-ctlx";
    return "";
}

/// The function a name names, as readline's rl_named_function finds it without case.
fn functionByName(name: Bytes) ?u16 {
    assert(functions.len < null_func);
    assert(name.len <= std.math.maxInt(u32));
    // Some names run the function of another: funmap.c's `vi-bword` and `vi-fword`, and
    // bashline.c's `insert-last-argument`.
    const aliases = [_][2]Bytes{
        .{ "vi-bword", "vi-backward-word" },
        .{ "vi-fword", "vi-forward-word" },
        .{ "insert-last-argument", "yank-last-arg" },
    };
    const canonical = for (aliases) |pair| {
        if (std.ascii.eqlIgnoreCase(name, pair[0])) break pair[1];
    } else name;
    for (functions, 0..) |f, i| if (std.ascii.eqlIgnoreCase(f, canonical)) return @intCast(i);
    return null;
}

fn newMap(s: *State, gpa: Allocator) Error!u16 {
    assert(s.maps.items.len <= max_maps);
    if (s.maps.items.len == max_maps) return error.Limit;
    try s.maps.append(gpa, @splat(.{}));
    assert(s.maps.items.len > 0);
    return @intCast(s.maps.items.len - 1);
}

fn empty(map: *const Map) bool {
    assert(map.len == any_key + 1);
    assert(any_key == 256);
    for (map[0..any_key]) |e| if (e.kind != .none) return false;
    return true;
}

/// Binds `keys` in `root` to `entry`, making keymaps as needed, as readline's
/// rl_generic_bind does. A keymap that shadows a function keeps it in ANYOTHERKEY, and
/// unbinding the last key of a keymap one level down folds the keymap back.
fn put(s: *State, gpa: Allocator, root: u16, keys: Bytes, entry: Entry) Error!void {
    assert(keys.len > 0);
    assert(keys.len <= max_keys);
    var map = root;
    var prev = root;
    var prev_key: u32 = keys[0];
    for (keys, 0..) |c, i| {
        if (i + 1 < keys.len) {
            const cur = s.maps.items[map][c];
            if (cur.kind != .map) {
                const new = try newMap(s, gpa);
                s.maps.items[map][c] = .{ .kind = .map, .value = new };
                const lower = functionByName("do-lowercase-version").?;
                const shadowed = cur.kind == .macro or cur.kind == .command or
                    (cur.kind == .func and cur.value != lower);
                if (shadowed) s.maps.items[new][any_key] = cur;
            }
            prev = map;
            prev_key = c;
            map = s.maps.items[map][c].value;
            continue;
        }
        var slot: u32 = c;
        var value = entry;
        if (s.maps.items[map][c].kind == .map) {
            prev = map;
            prev_key = c;
            map = s.maps.items[map][c].value;
            slot = any_key;
            if (value.kind == .none) value = .{ .kind = .func, .value = null_func };
        }
        s.maps.items[map][slot] = value;
    }
    if (entry.kind != .none or map == root) return;
    const up = &s.maps.items[prev][prev_key];
    if (up.kind != .map or up.value != map) return;
    const other = s.maps.items[map][any_key];
    if (other.kind == .macro or other.kind == .map or !empty(&s.maps.items[map])) return;
    up.* = other;
}

/// Translates a key sequence as readline's rl_translate_keyseq does: `\C-` and `\M-`
/// prefixes, the escapes of `echo -e`, `\d` for RUBOUT, and octal and hex bytes.
fn translate(seq: Bytes, out: []u8) ?[]u8 {
    assert(out.len > 0);
    assert(seq.len <= std.math.maxInt(u32));
    var n: u32 = 0;
    var control = false;
    var meta = false;
    var i: u32 = 0;
    while (i < seq.len or control or meta) : (i += 1) {
        var c: u8 = if (i < seq.len) seq[i] else 0;
        if (c == '\\' and i + 1 < seq.len) {
            i += 1;
            c = seq[i];
            if ((c == 'C' or c == 'M') and i + 1 < seq.len and seq[i + 1] == '-') {
                i += 1;
                if (c == 'C') control = true else meta = true;
                continue;
            }
            c = escape(seq, &i);
        }
        if (control) c = if (c == '?') 0x7f else std.ascii.toUpper(c) & 0x1f;
        if (meta) c |= 0x80;
        control = false;
        meta = false;
        if (n == out.len) return null;
        out[n] = c;
        n += 1;
        if (i >= seq.len) break;
    }
    assert(n <= out.len);
    return out[0..n];
}

/// The byte of the escape whose letter `seq[i.*]` holds, leaving `i` on its last byte.
fn escape(seq: Bytes, i: *u32) u8 {
    assert(i.* < seq.len);
    assert(i.* > 0);
    const c = seq[i.*];
    switch (c) {
        'a' => return 0x07,
        'b' => return 0x08,
        'd' => return 0x7f,
        'e' => return 0x1b,
        'f' => return 0x0c,
        'n' => return '\n',
        'r' => return '\r',
        't' => return '\t',
        'v' => return 0x0b,
        '0'...'7' => {
            var v: u32 = c - '0';
            var k: u32 = 0;
            while (k < 2 and i.* + 1 < seq.len and seq[i.* + 1] >= '0' and seq[i.* + 1] <= '7') {
                i.* += 1;
                k += 1;
                v = v * 8 + seq[i.*] - '0';
            }
            return @truncate(v);
        },
        'x' => {
            var v: u32 = 0;
            var k: u32 = 0;
            while (k < 2 and i.* + 1 < seq.len) : (k += 1) {
                const d = std.fmt.charToDigit(seq[i.* + 1], 16) catch break;
                i.* += 1;
                v = v * 16 + d;
            }
            return if (k == 0) 'x' else @truncate(v);
        },
        else => return c,
    }
}

/// Appends a key's name as readline's _rl_get_keyname writes it into an inputrc line.
fn keyname(out: *std.ArrayList(u8), a: Allocator, key: u32) Error!void {
    assert(key <= any_key);
    assert(out.items.len <= std.math.maxInt(u32));
    if (key == any_key) return;
    if (key == 0x1b) return out.appendSlice(a, "\\e");
    var c: u32 = key;
    if (c < 0x20 or c == 0x7f) {
        try out.appendSlice(a, "\\C-");
        c = if (c == 0x7f) '?' else std.ascii.toLower(@intCast(c | 0x40));
    }
    if (c >= 128 and c <= 159) {
        try out.print(a, "\\2{d}", .{(c - 128) / 8});
        c = (c % 8) + '0';
    } else if (c >= 160) {
        try out.print(a, "\\{d}{d}", .{ (c >> 6) & 7, (c >> 3) & 7 });
        c = (c % 8) + '0';
    }
    if (c == '\\' or c == '"') try out.append(a, '\\');
    try out.append(a, @intCast(c));
}

/// A macro's bytes as readline's _rl_untranslate_macro_value prints them.
fn untranslate(a: Allocator, value: Bytes) Error!Bytes {
    assert(value.len <= std.math.maxInt(u32));
    var out: std.ArrayList(u8) = .empty;
    for (value) |byte| {
        var c = byte;
        if (c >= 0x80) {
            try out.appendSlice(a, "\\M-");
            c &= 0x7f;
        }
        if (c == 0x1b) {
            try out.appendSlice(a, "\\e");
            continue;
        }
        if (c < 0x20 or c == 0x7f) {
            try out.appendSlice(a, "\\C-");
            c = if (c == 0x7f) '?' else std.ascii.toLower(c | 0x40);
        }
        if (c == '\\' or c == '"') try out.append(a, '\\');
        try out.append(a, c);
    }
    assert(out.items.len >= value.len);
    return out.items;
}

/// Fills the three keymaps with bash 5.3's default bindings.
fn init(s: *State, gpa: Allocator) Error!void {
    assert(s.maps.items.len == 0);
    for (0..3) |_| _ = try newMap(s, gpa);
    const insert: Entry = .{ .kind = .func, .value = functionByName("self-insert").? };
    for (1..any_key) |c| {
        if (c >= 0x20 and c != 0x7f) s.maps.items[emacs][c] = insert;
        s.maps.items[vi_insert][c] = insert;
    }
    const lower: Entry = .{ .kind = .func, .value = functionByName("do-lowercase-version").? };
    for ('A'..'Z' + 1) |c| {
        try put(s, gpa, emacs, &.{ 0x18, @intCast(c) }, lower);
        try put(s, gpa, emacs, &.{ 0x1b, @intCast(c) }, lower);
    }
    try load(s, gpa, emacs, emacs_text);
    try load(s, gpa, vi_insert, vi_insert_text);
    try load(s, gpa, vi_command, vi_command_text);
    assert(s.maps.items.len > 3);
}

/// Binds each line of a default text: a key sequence, a space, and a function name.
fn load(s: *State, gpa: Allocator, root: u16, text: Bytes) Error!void {
    assert(root < 3);
    assert(text.len > 0);
    var it = std.mem.splitScalar(u8, text, '\n');
    var buf: [max_keys]u8 = undefined;
    while (it.next()) |line| {
        const sep = std.mem.findScalarLast(u8, line, ' ').?;
        const keys = translate(line[0..sep], &buf).?;
        const f = functionByName(line[sep + 1 ..]).?;
        try put(s, gpa, root, keys, .{ .kind = .func, .value = f });
    }
}

/// Returns the shell's keymaps, made on first use.
fn state(sh: *Shell) Error!*State {
    assert(sh.frames.items.len <= interp.max_frames);
    if (sh.bind) |s| return s;
    const s = try sh.gpa.create(State);
    s.* = .{};
    errdefer {
        s.deinit(sh.gpa);
        sh.gpa.destroy(s);
    }
    try init(s, sh.gpa);
    sh.bind = s;
    assert(sh.bind != null);
    return s;
}

const Leaf = struct { seq: Bytes, entry: Entry };

/// Every bound key sequence below `root`, in the order readline's rl_invoking_keyseqs and
/// rl_macro_dumper visit them: by key, each keymap in its key's place, ANYOTHERKEY last.
fn leaves(s: *const State, a: Allocator, root: u16) Error![]Leaf {
    assert(root < s.maps.items.len);
    assert(s.maps.items.len <= max_maps);
    const Frame = struct { map: u16, key: u32, len: u32 };
    var stack: [max_keys]Frame = undefined;
    stack[0] = .{ .map = root, .key = 0, .len = 0 };
    var depth: u32 = 1;
    var prefix: std.ArrayList(u8) = .empty;
    var out: std.ArrayList(Leaf) = .empty;
    var steps: u32 = 0;
    while (depth > 0) : (steps += 1) {
        assert(steps <= max_maps * (any_key + 2));
        const top = &stack[depth - 1];
        if (top.key > any_key) {
            depth -= 1;
            continue;
        }
        const key = top.key;
        top.key += 1;
        const e = s.maps.items[top.map][key];
        if (e.kind == .none) continue;
        prefix.shrinkRetainingCapacity(top.len);
        try keyname(&prefix, a, key);
        if (e.kind != .map) {
            try out.append(a, .{ .seq = try a.dupe(u8, prefix.items), .entry = e });
            continue;
        }
        if (depth == max_keys) continue;
        stack[depth] = .{ .map = e.value, .key = 0, .len = @intCast(prefix.items.len) };
        depth += 1;
    }
    return out.items;
}

/// The key sequences that run function `f` below `root`.
fn invokers(s: *const State, a: Allocator, root: u16, f: u16) Error![]Bytes {
    assert(f < functions.len);
    assert(root < s.maps.items.len);
    var out: std.ArrayList(Bytes) = .empty;
    for (try leaves(s, a, root)) |l| {
        if (l.entry.kind == .func and l.entry.value == f) try out.append(a, l.seq);
    }
    return out.items;
}

/// Prints the key sequences of one function, as readline's rl_print_keybinding does.
fn printFunction(sh: *Shell, list: []const Leaf, name: Bytes, readable: bool) Error!void {
    assert(name.len <= std.math.maxInt(u32));
    assert(list.len <= max_maps * (any_key + 1));
    const f = functionByName(name);
    var seqs: std.ArrayList(Bytes) = .empty;
    if (f) |k| for (list) |l| {
        if (l.entry.kind == .func and l.entry.value == k) try seqs.append(sh.alloc(), l.seq);
    };
    const found = seqs.items;
    if (readable) {
        if (found.len == 0) return sh.print(1, "# {s} (not bound)\n", .{name});
        for (found) |seq| try sh.print(1, "\"{s}\": {s}\n", .{ seq, name });
        return;
    }
    if (found.len == 0) return sh.print(1, "{s} is not bound to any keys\n", .{name});
    try sh.print(1, "{s} can be found on ", .{name});
    try printSeqs(sh, found);
}

/// Prints up to five key sequences, then `...` when more follow.
fn printSeqs(sh: *Shell, seqs: []const Bytes) Error!void {
    assert(seqs.len > 0);
    assert(seqs.len <= max_maps * (any_key + 1));
    for (seqs[0..@min(seqs.len, 5)], 0..) |seq, j| {
        const sep: Bytes = if (j + 1 < seqs.len) ", " else ".\n";
        try sh.print(1, "\"{s}\"{s}", .{ seq, sep });
    }
    if (seqs.len > 5) try sh.write(1, "...\n");
}

/// `bind -p` and `bind -P`: each function and its key sequences (rl_function_dumper).
fn dumpFunctions(sh: *Shell, s: *const State, readable: bool) Error!void {
    assert(s.current < s.maps.items.len);
    assert(functions.len > 0);
    const list = try leaves(s, sh.alloc(), s.current);
    try sh.write(1, "\n");
    for (functions) |name| try printFunction(sh, list, name, readable);
}

/// `bind -s`, `bind -S` and `bind -X`: the macros or the shell commands.
fn dumpStrings(sh: *Shell, s: *const State, kind: Kind, readable: bool) Error!void {
    assert(kind == .macro or kind == .command);
    assert(s.current < s.maps.items.len);
    const a = sh.alloc();
    for (try leaves(s, a, s.current)) |l| {
        if (l.entry.kind != kind) continue;
        const value = try untranslate(a, s.strings.items[l.entry.value]);
        if (!readable) {
            try sh.print(1, "{s} outputs {s}\n", .{ l.seq, value });
        } else if (kind == .macro) {
            try sh.print(1, "\"{s}\": \"{s}\"\n", .{ l.seq, value });
        } else try sh.print(1, "\"{s}\" \"{s}\"\n", .{ l.seq, value });
    }
}

/// `bind -v` and `bind -V`: each variable and its value (rl_variable_dumper).
fn dumpVariables(sh: *Shell, s: *const State, readable: bool) Error!void {
    assert(bool_vars.len <= 64);
    assert(s.current < s.maps.items.len);
    for (bool_vars, 0..) |name, k| {
        const on = s.bools & (@as(u64, 1) << @intCast(k)) != 0;
        try printVariable(sh, name, if (on) "on" else "off", readable);
    }
    for (string_vars, 0..) |v, k| {
        const value = if (std.mem.eql(u8, v[0], "keymap"))
            keymapName(s, s.current)
        else
            s.values[k] orelse v[1];
        try printVariable(sh, v[0], value, readable);
    }
}

fn printVariable(sh: *Shell, name: Bytes, value: Bytes, readable: bool) Error!void {
    assert(name.len > 0);
    assert(value.len <= std.math.maxInt(u32));
    if (readable) return sh.print(1, "set {s} {s}\n", .{ name, value });
    try sh.print(1, "{s} is set to `{s}'\n", .{ name, value });
}

/// `bind -q NAME` (bind.def, query_bindings).
fn query(sh: *Shell, s: *const State, name: Bytes) Error!u8 {
    assert(s.current < s.maps.items.len);
    assert(name.len <= std.math.maxInt(u32));
    const f = functionByName(name) orelse {
        sh.report("bind: `{s}': unknown function name", .{name});
        return 1;
    };
    const seqs = try invokers(s, sh.alloc(), s.current, f);
    if (seqs.len == 0) {
        try sh.print(1, "{s} is not bound to any keys.\n", .{name});
        return 1;
    }
    try sh.print(1, "{s} can be invoked via ", .{name});
    try printSeqs(sh, seqs);
    return 0;
}

/// `bind -u NAME`: unbinds every key sequence of a function (rl_unbind_function_in_map).
fn unbindFunction(sh: *Shell, s: *State, name: Bytes) u8 {
    assert(s.current < s.maps.items.len);
    assert(name.len <= std.math.maxInt(u32));
    const f = functionByName(name) orelse {
        sh.report("bind: `{s}': unknown function name", .{name});
        return 1;
    };
    var stack: [max_maps]u16 = undefined;
    stack[0] = s.current;
    var depth: u32 = 1;
    while (depth > 0) {
        depth -= 1;
        const map = &s.maps.items[stack[depth]];
        for (map) |*e| {
            if (e.kind == .func and e.value == f) e.* = .{};
            if (e.kind == .map and depth < max_maps) {
                stack[depth] = e.value;
                depth += 1;
            }
        }
    }
    return 0;
}

/// `bind -r SEQ`: unbinds one key sequence (bind.def, unbind_keyseq).
fn unbindSeq(sh: *Shell, s: *State, seq: Bytes) Error!u8 {
    assert(s.current < s.maps.items.len);
    assert(seq.len <= std.math.maxInt(u32));
    var buf: [max_keys]u8 = undefined;
    const keys = translate(seq, &buf) orelse {
        sh.report("bind: `{s}': cannot unbind", .{seq});
        return 1;
    };
    if (keys.len == 0) return 0;
    var map = s.current;
    for (keys, 0..) |c, i| {
        const e = s.maps.items[map][c];
        if (e.kind == .map and i + 1 < keys.len) {
            map = e.value;
            continue;
        }
        if (i + 1 < keys.len or e.kind == .none) return 0;
    }
    try put(s, sh.gpa, s.current, keys, .{});
    return 0;
}

/// Stores a macro or command string and returns its index.
fn store(s: *State, gpa: Allocator, text: Bytes) Error!u16 {
    assert(s.strings.items.len <= max_strings);
    assert(text.len <= std.math.maxInt(u32));
    if (s.strings.items.len == max_strings) return error.Limit;
    try s.strings.append(gpa, try gpa.dupe(u8, text));
    return @intCast(s.strings.items.len - 1);
}

/// The end of a string that starts at `start`, honoring backslashes, as bash's
/// isolate_sequence and readline's _rl_skip_to_delim scan it.
fn skipTo(line: Bytes, start: u32, delim: u8) u32 {
    assert(start <= line.len);
    assert(line.len <= std.math.maxInt(u32));
    var i = start;
    while (i < line.len and line[i] != delim) : (i += 1) {
        if (line[i] == '\\' and i + 1 < line.len) i += 1;
    }
    return i;
}

/// `bind -x '"SEQ": COMMAND'` (bashline.c, bind_keyseq_to_unix_command).
fn bindCommand(sh: *Shell, s: *State, line: Bytes) Error!u8 {
    assert(s.current < s.maps.items.len);
    assert(line.len <= std.math.maxInt(u32));
    var i: u32 = @intCast(line.len - std.mem.trimStart(u8, line, " \t").len);
    if (i >= line.len or line[i] != '"') {
        sh.report("bind: {s}: first non-whitespace character is not `\"'", .{line});
        return 1;
    }
    const end = skipTo(line, i + 1, '"');
    if (end >= line.len) {
        sh.report("bind: no closing `\"' in {s}", .{line});
        return 1;
    }
    const seq = line[i + 1 .. end];
    i = end;
    while (i < line.len and line[i] != ':' and line[i] != ' ' and line[i] != '\t') i += 1;
    if (i >= line.len) {
        sh.report("bind: {s}: missing separator", .{line});
        return 1;
    }
    const raw = line[i] == ':';
    i += 1;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    const quote: u8 = if (i < line.len and (line[i] == '"' or line[i] == '\'')) line[i] else 0;
    // A blank separator wants the command in double quotes, as isolate_sequence checks.
    if (!raw and quote != '"') {
        sh.report("bind: {s}: first non-whitespace character is not `\"'", .{line});
        return 1;
    }
    if (quote != 0) i += 1;
    const stop = if (quote != 0) skipTo(line, i, quote) else @as(u32, @intCast(line.len));
    if (quote != 0 and stop >= line.len) {
        sh.report("bind: no closing `{c}' in {s}", .{ quote, line });
        return 1;
    }
    var kbuf: [max_keys]u8 = undefined;
    const keys = translate(seq, &kbuf) orelse return 1;
    if (keys.len == 0) return 1;
    const value = line[i..stop];
    const text = if (raw) value else translate(value, try sh.alloc().alloc(u8, value.len + 1)).?;
    try put(s, sh.gpa, s.current, keys, .{ .kind = .command, .value = try store(s, sh.gpa, text) });
    return 0;
}

/// Binds one inputrc line: `set NAME VALUE`, `"SEQ": FUNCTION`, `"SEQ": "MACRO"`, or
/// `KEYNAME: FUNCTION`, as readline's rl_parse_and_bind reads it.
fn parseAndBind(sh: *Shell, s: *State, text: Bytes) Error!void {
    assert(s.current < s.maps.items.len);
    assert(text.len <= std.math.maxInt(u32));
    const line = std.mem.trimStart(u8, text, " \t");
    if (line.len == 0 or line[0] == '#' or line[0] == '$') return;
    var i: u32 = 0;
    if (line[0] == '"') {
        i = skipTo(line, 1, '"');
        if (i >= line.len) return;
        i += 1;
    }
    while (i < line.len and line[i] != ':' and line[i] != ' ' and line[i] != '\t') i += 1;
    if (i == 0) return;
    const key = line[0..i];
    const sep = i < line.len;
    if (i < line.len) i += 1;
    if (std.ascii.eqlIgnoreCase(key, "set")) return setVariable(sh, s, line[i..]);
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    const start = i;
    const quote: u8 = if (i < line.len and (line[i] == '"' or line[i] == '\'')) line[i] else 0;
    if (quote != 0) {
        i = skipTo(line, i + 1, quote);
        if (i >= line.len) return;
        i += 1;
    }
    while (i < line.len and line[i] != ' ' and line[i] != '\t') i += 1;
    if (!sep) return;
    const target = line[start..i];
    var buf: [max_keys]u8 = undefined;
    const keys = (if (key[0] == '"')
        translate(key[1..skipTo(key, 1, '"')], &buf)
    else
        oldKey(key, &buf)) orelse return;
    if (keys.len == 0) return;
    if (quote != 0) {
        const closed = target.len > 1 and target[target.len - 1] == quote;
        const body = target[1 .. target.len - @intFromBool(closed)];
        const macro = translate(body, try sh.alloc().alloc(u8, body.len + 1)).?;
        const index = try store(s, sh.gpa, macro);
        return put(s, sh.gpa, s.current, keys, .{ .kind = .macro, .value = index });
    }
    const f = functionByName(target);
    const entry: Entry = if (f) |k| .{ .kind = .func, .value = k } else .{};
    try put(s, sh.gpa, s.current, keys, entry);
}

/// The key of an old-style key name such as `Control-u` or `Meta-Rubout`.
fn oldKey(name: Bytes, buf: []u8) ?[]u8 {
    assert(buf.len > 0);
    assert(name.len > 0);
    const dash = std.mem.findScalarLast(u8, name, '-');
    const base = if (dash) |d| name[d + 1 ..] else name;
    if (base.len == 0) return null;
    const names = [_]struct { Bytes, u8 }{
        .{ "DEL", 0x7f },     .{ "ESC", 0x1b },  .{ "Escape", 0x1b }, .{ "LFD", '\n' },
        .{ "Newline", '\n' }, .{ "RET", '\r' },  .{ "Return", '\r' }, .{ "Rubout", 0x7f },
        .{ "SPC", ' ' },      .{ "Space", ' ' }, .{ "Tab", 0x09 },
    };
    var key: u8 = base[0];
    for (names) |n| if (std.ascii.eqlIgnoreCase(base, n[0])) {
        key = n[1];
    };
    const control = for ([_]Bytes{ "Control-", "C-", "CTRL-" }) |p| {
        if (std.ascii.findIgnoreCase(name, p) != null) break true;
    } else false;
    const meta = std.ascii.findIgnoreCase(name, "Meta") != null or
        std.ascii.findIgnoreCase(name, "M-") != null;
    if (dash != null and !control and !meta) return null;
    if (control) key = std.ascii.toUpper(key) & 0x1f;
    if (meta) key |= 0x80;
    buf[0] = key;
    return buf[0..1];
}

/// `set NAME VALUE` (rl_variable_bind): booleans take on, off, 1, or nothing for on.
fn setVariable(sh: *Shell, s: *State, text: Bytes) Error!void {
    assert(s.current < s.maps.items.len);
    assert(text.len <= std.math.maxInt(u32));
    var it = std.mem.tokenizeAny(u8, text, " \t");
    const name = it.next() orelse return;
    const rest = std.mem.trim(u8, it.rest(), " \t");
    for (bool_vars, 0..) |v, k| if (std.ascii.eqlIgnoreCase(v, name)) {
        const word = rest[0 .. std.mem.findAny(u8, rest, " \t") orelse rest.len];
        const on = word.len == 0 or std.ascii.eqlIgnoreCase(word, "on") or eql(word, "1");
        const bit = @as(u64, 1) << @intCast(k);
        s.bools = if (on) s.bools | bit else s.bools & ~bit;
        return;
    };
    for (string_vars, 0..) |v, k| if (std.ascii.eqlIgnoreCase(v[0], name)) {
        const value = if (rest.len > 0 and rest[0] == '"') rest[1..skipTo(rest, 1, '"')] else rest;
        if (eql(v[0], "keymap")) {
            if (keymapByName(s, value)) |map| s.current = map;
            return;
        }
        if (eql(v[0], "editing-mode")) {
            if (!eql(value, "vi") and !eql(value, "emacs")) return;
            s.current = if (eql(value, "vi")) vi_insert else emacs;
        }
        if (s.values[k]) |old| sh.gpa.free(old);
        s.values[k] = try sh.gpa.dupe(u8, value);
        return;
    };
    sh.report("bind: {s}: unknown variable name", .{name});
}

fn eql(a: Bytes, b: Bytes) bool {
    assert(a.len <= std.math.maxInt(u32));
    assert(b.len <= std.math.maxInt(u32));
    return std.mem.eql(u8, a, b);
}

const usage = "bind: usage: bind [-lpsvPSVX] [-m keymap] [-f filename] [-q name] [-u name] " ++
    "[-r keyseq] [-x keyseq:shell-command] [keyseq:readline-function or readline-command]";

/// The options of one `bind` call: the flags it set, by letter, and their arguments.
const Options = struct {
    flags: u64 = 0,
    args: [26]?Bytes = @splat(null),

    fn has(o: *const Options, c: u8) bool {
        assert(std.ascii.isAlphabetic(c));
        assert(o.flags <= std.math.maxInt(u64));
        return o.flags & (@as(u64, 1) << @intCast(flag(c))) != 0;
    }

    fn arg(o: *const Options, c: u8) ?Bytes {
        assert(std.ascii.isLower(c));
        assert(o.args.len == 26);
        return o.args[c - 'a'];
    }
};

fn flag(c: u8) u8 {
    assert(std.ascii.isAlphabetic(c));
    assert(c < 128);
    return if (std.ascii.isLower(c)) c - 'a' else c - 'A' + 26;
}

/// Reads options as bash's internal_getopt reads `lvpVPsSXf:q:u:m:r:x:`. Returns the index
/// of the first operand, or null after it reports an error.
fn parseOptions(sh: *Shell, argv: []const Bytes, o: *Options) ?u32 {
    assert(argv.len > 0);
    assert(o.flags == 0);
    var i: u32 = 1;
    while (i < argv.len and argv[i].len > 1 and argv[i][0] == '-') : (i += 1) {
        const word = argv[i];
        if (eql(word, "--")) return i + 1;
        var k: u32 = 1;
        while (k < word.len) : (k += 1) {
            const c = word[k];
            if (!std.ascii.isAlphabetic(c) or std.mem.findScalar(u8, "lvpVPsSXfqumrx", c) == null) {
                sh.report("bind: -{c}: invalid option", .{c});
                sh.usage(usage, .{});
                return null;
            }
            o.flags |= @as(u64, 1) << @intCast(flag(c));
            if (std.mem.findScalar(u8, "fqumrx", c) == null) continue;
            if (k + 1 < word.len) {
                o.args[c - 'a'] = word[k + 1 ..];
            } else if (i + 1 < argv.len) {
                i += 1;
                o.args[c - 'a'] = argv[i];
            } else {
                sh.report("bind: -{c}: option requires an argument", .{c});
                sh.usage(usage, .{});
                return null;
            }
            break;
        }
    }
    return i;
}

/// The `bind` builtin (bash 5.3's builtins/bind.def, bind_builtin).
pub fn builtin(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    sh.report("bind: warning: line editing not enabled", .{});
    const s = try state(sh);
    var o: Options = .{};
    const at = parseOptions(sh, argv, &o) orelse return 2;
    const saved = s.current;
    if (o.arg('m')) |name| {
        s.current = keymapByName(s, name) orelse {
            sh.report("bind: `{s}': invalid keymap name", .{name});
            return 1;
        };
    }
    defer if (o.arg('m') != null) {
        s.current = saved;
    };
    return try run(sh, s, &o, argv[at..]);
}

/// Carries out the options in bind.def's order, then binds each operand.
fn run(sh: *Shell, s: *State, o: *const Options, operands: []const Bytes) Error!u8 {
    assert(s.current < s.maps.items.len);
    assert(operands.len <= std.math.maxInt(u32));
    var list = operands;
    if (o.has('l')) for (functions) |name| try sh.print(1, "{s}\n", .{name});
    for ([_]u8{ 'p', 'P' }) |c| if (o.has(c)) {
        if (list.len == 0) {
            try dumpFunctions(sh, s, c == 'p');
            continue;
        }
        const leaf = try leaves(s, sh.alloc(), s.current);
        for (list) |name| try printFunction(sh, leaf, name, c == 'p');
        if (c == 'p' and !o.has('P')) list = &.{};
    };
    if (o.has('s')) try dumpStrings(sh, s, .macro, true);
    if (o.has('S')) try dumpStrings(sh, s, .macro, false);
    if (o.has('v')) try dumpVariables(sh, s, true);
    if (o.has('V')) try dumpVariables(sh, s, false);
    if (o.arg('f')) |path| {
        const text = sh.readPath(sh.alloc(), path) catch {
            sh.report("bind: {s}: cannot read: No such file or directory", .{path});
            return 1;
        };
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| try parseAndBind(sh, s, line);
    }
    var status: u8 = 0;
    if (o.arg('q')) |name| status = try query(sh, s, name);
    if (o.arg('u')) |name| status = unbindFunction(sh, s, name);
    if (o.arg('r')) |seq| return try unbindSeq(sh, s, seq);
    if (o.arg('x')) |line| status = try bindCommand(sh, s, line);
    if (o.has('X')) try dumpStrings(sh, s, .command, true);
    for (list) |line| try parseAndBind(sh, s, line);
    return status;
}

const bool_vars = [_]Bytes{
    "bind-tty-special-chars",     "blink-matching-paren",           "byte-oriented",
    "colored-completion-prefix",  "colored-stats",                  "completion-ignore-case",
    "completion-map-case",        "convert-meta",                   "disable-completion",
    "echo-control-characters",    "enable-active-region",           "enable-bracketed-paste",
    "enable-keypad",              "enable-meta-key",                "expand-tilde",
    "force-meta-prefix",          "history-preserve-point",         "horizontal-scroll-mode",
    "input-meta",                 "mark-directories",               "mark-modified-lines",
    "mark-symlinked-directories", "match-hidden-files",             "menu-complete-display-prefix",
    "meta-flag",                  "output-meta",                    "page-completions",
    "prefer-visible-bell",        "print-completions-horizontally", "revert-all-at-newline",
    "search-ignore-case",         "show-all-if-ambiguous",          "show-all-if-unmodified",
    "show-mode-in-prompt",        "skip-completed-text",            "visible-stats",
};

const bools_on = [_]Bytes{
    "bind-tty-special-chars", "echo-control-characters", "enable-meta-key", "input-meta",
    "mark-directories",       "match-hidden-files",      "meta-flag",       "output-meta",
    "page-completions",       "prefer-visible-bell",
};

const string_vars = [_][2]Bytes{
    .{ "bell-style", "audible" },
    .{ "comment-begin", "#" },
    .{ "completion-display-width", "-1" },
    .{ "completion-prefix-display-length", "0" },
    .{ "completion-query-items", "100" },
    .{ "editing-mode", "emacs" },
    .{ "emacs-mode-string", "@" },
    .{ "history-size", "-1" },
    .{ "keymap", "emacs" },
    .{ "keyseq-timeout", "500" },
    .{ "vi-cmd-mode-string", "(cmd)" },
    .{ "vi-ins-mode-string", "(ins)" },
};

const function_names =
    \\abort
    \\accept-line
    \\alias-expand-line
    \\arrow-key-prefix
    \\backward-byte
    \\backward-char
    \\backward-delete-char
    \\backward-kill-line
    \\backward-kill-word
    \\backward-word
    \\bash-vi-complete
    \\beginning-of-history
    \\beginning-of-line
    \\bracketed-paste-begin
    \\call-last-kbd-macro
    \\capitalize-word
    \\character-search
    \\character-search-backward
    \\clear-display
    \\clear-screen
    \\complete
    \\complete-command
    \\complete-filename
    \\complete-hostname
    \\complete-into-braces
    \\complete-username
    \\complete-variable
    \\copy-backward-word
    \\copy-forward-word
    \\copy-region-as-kill
    \\dabbrev-expand
    \\delete-char
    \\delete-char-or-list
    \\delete-horizontal-space
    \\digit-argument
    \\display-shell-version
    \\do-lowercase-version
    \\downcase-word
    \\dump-functions
    \\dump-macros
    \\dump-variables
    \\dynamic-complete-history
    \\edit-and-execute-command
    \\emacs-editing-mode
    \\end-kbd-macro
    \\end-of-history
    \\end-of-line
    \\exchange-point-and-mark
    \\execute-named-command
    \\export-completions
    \\fetch-history
    \\forward-backward-delete-char
    \\forward-byte
    \\forward-char
    \\forward-search-history
    \\forward-word
    \\glob-complete-word
    \\glob-expand-word
    \\glob-list-expansions
    \\history-and-alias-expand-line
    \\history-expand-line
    \\history-search-backward
    \\history-search-forward
    \\history-substring-search-backward
    \\history-substring-search-forward
    \\insert-comment
    \\insert-completions
    \\insert-last-argument
    \\kill-line
    \\kill-region
    \\kill-whole-line
    \\kill-word
    \\magic-space
    \\menu-complete
    \\menu-complete-backward
    \\next-history
    \\next-screen-line
    \\non-incremental-forward-search-history
    \\non-incremental-forward-search-history-again
    \\non-incremental-reverse-search-history
    \\non-incremental-reverse-search-history-again
    \\old-menu-complete
    \\operate-and-get-next
    \\overwrite-mode
    \\possible-command-completions
    \\possible-completions
    \\possible-filename-completions
    \\possible-hostname-completions
    \\possible-username-completions
    \\possible-variable-completions
    \\previous-history
    \\previous-screen-line
    \\print-last-kbd-macro
    \\quoted-insert
    \\re-read-init-file
    \\redraw-current-line
    \\reverse-search-history
    \\revert-line
    \\self-insert
    \\set-mark
    \\shell-backward-kill-word
    \\shell-backward-word
    \\shell-expand-line
    \\shell-forward-word
    \\shell-kill-word
    \\shell-transpose-words
    \\skip-csi-sequence
    \\spell-correct-word
    \\start-kbd-macro
    \\tab-insert
    \\tilde-expand
    \\transpose-chars
    \\transpose-words
    \\tty-status
    \\undo
    \\universal-argument
    \\unix-filename-rubout
    \\unix-line-discard
    \\unix-word-rubout
    \\upcase-word
    \\vi-append-eol
    \\vi-append-mode
    \\vi-arg-digit
    \\vi-bWord
    \\vi-back-to-indent
    \\vi-backward-bigword
    \\vi-backward-word
    \\vi-bword
    \\vi-change-case
    \\vi-change-char
    \\vi-change-to
    \\vi-char-search
    \\vi-column
    \\vi-complete
    \\vi-delete
    \\vi-delete-to
    \\vi-eWord
    \\vi-edit-and-execute-command
    \\vi-editing-mode
    \\vi-end-bigword
    \\vi-end-word
    \\vi-eof-maybe
    \\vi-eword
    \\vi-fWord
    \\vi-fetch-history
    \\vi-first-print
    \\vi-forward-bigword
    \\vi-forward-word
    \\vi-fword
    \\vi-goto-mark
    \\vi-insert-beg
    \\vi-insertion-mode
    \\vi-match
    \\vi-movement-mode
    \\vi-next-word
    \\vi-overstrike
    \\vi-overstrike-delete
    \\vi-prev-word
    \\vi-put
    \\vi-redo
    \\vi-replace
    \\vi-rubout
    \\vi-search
    \\vi-search-again
    \\vi-set-mark
    \\vi-subst
    \\vi-tilde-expand
    \\vi-undo
    \\vi-unix-word-rubout
    \\vi-yank-arg
    \\vi-yank-pop
    \\vi-yank-to
    \\yank
    \\yank-last-arg
    \\yank-nth-arg
    \\yank-pop
;

const emacs_text =
    \\\C-g abort
    \\\C-x\C-g abort
    \\\e\C-g abort
    \\\C-j accept-line
    \\\C-m accept-line
    \\\C-b backward-char
    \\\eOD backward-char
    \\\e[D backward-char
    \\\C-h backward-delete-char
    \\\C-? backward-delete-char
    \\\C-x\C-? backward-kill-line
    \\\e\C-h backward-kill-word
    \\\e\C-? backward-kill-word
    \\\e[1;3D backward-word
    \\\e[1;5D backward-word
    \\\eb backward-word
    \\\e< beginning-of-history
    \\\C-a beginning-of-line
    \\\eOH beginning-of-line
    \\\e[H beginning-of-line
    \\\e[200~ bracketed-paste-begin
    \\\C-xe call-last-kbd-macro
    \\\ec capitalize-word
    \\\C-] character-search
    \\\e\C-] character-search-backward
    \\\e\C-l clear-display
    \\\C-l clear-screen
    \\\C-i complete
    \\\e\e complete
    \\\e! complete-command
    \\\e/ complete-filename
    \\\e@ complete-hostname
    \\\e{ complete-into-braces
    \\\e~ complete-username
    \\\e$ complete-variable
    \\\C-d delete-char
    \\\e\\ delete-horizontal-space
    \\\e- digit-argument
    \\\e0 digit-argument
    \\\e1 digit-argument
    \\\e2 digit-argument
    \\\e3 digit-argument
    \\\e4 digit-argument
    \\\e5 digit-argument
    \\\e6 digit-argument
    \\\e7 digit-argument
    \\\e8 digit-argument
    \\\e9 digit-argument
    \\\C-x\C-v display-shell-version
    \\\el downcase-word
    \\\e\C-i dynamic-complete-history
    \\\C-x\C-e edit-and-execute-command
    \\\C-x) end-kbd-macro
    \\\e> end-of-history
    \\\C-e end-of-line
    \\\eOF end-of-line
    \\\e[F end-of-line
    \\\C-x\C-x exchange-point-and-mark
    \\\ex execute-named-command
    \\\C-f forward-char
    \\\eOC forward-char
    \\\e[C forward-char
    \\\C-s forward-search-history
    \\\e[1;3C forward-word
    \\\e[1;5C forward-word
    \\\ef forward-word
    \\\eg glob-complete-word
    \\\C-x* glob-expand-word
    \\\C-xg glob-list-expansions
    \\\e^ history-expand-line
    \\\e# insert-comment
    \\\e* insert-completions
    \\\C-k kill-line
    \\\e[3;5~ kill-word
    \\\ed kill-word
    \\\C-n next-history
    \\\eOB next-history
    \\\e[B next-history
    \\\en non-incremental-forward-search-history
    \\\ep non-incremental-reverse-search-history
    \\\C-o operate-and-get-next
    \\\C-x! possible-command-completions
    \\\e= possible-completions
    \\\e? possible-completions
    \\\C-x/ possible-filename-completions
    \\\C-x@ possible-hostname-completions
    \\\C-x~ possible-username-completions
    \\\C-x$ possible-variable-completions
    \\\C-p previous-history
    \\\eOA previous-history
    \\\e[A previous-history
    \\\C-q quoted-insert
    \\\C-v quoted-insert
    \\\C-x\C-r re-read-init-file
    \\\C-r reverse-search-history
    \\\e\C-r revert-line
    \\\er revert-line
    \\\C-@ set-mark
    \\\e  set-mark
    \\\e\C-b shell-backward-word
    \\\e\C-e shell-expand-line
    \\\e\C-f shell-forward-word
    \\\e\C-d shell-kill-word
    \\\e\C-t shell-transpose-words
    \\\C-xs spell-correct-word
    \\\C-x( start-kbd-macro
    \\\e& tilde-expand
    \\\C-t transpose-chars
    \\\et transpose-words
    \\\C-x\C-u undo
    \\\C-_ undo
    \\\C-u unix-line-discard
    \\\C-w unix-word-rubout
    \\\eu upcase-word
    \\\C-y yank
    \\\e. yank-last-arg
    \\\e_ yank-last-arg
    \\\e\C-y yank-nth-arg
    \\\ey yank-pop
;

const vi_insert_text =
    \\\C-j accept-line
    \\\C-m accept-line
    \\\eOD backward-char
    \\\e[D backward-char
    \\\C-h backward-delete-char
    \\\C-? backward-delete-char
    \\\e[1;3D backward-word
    \\\e[1;5D backward-word
    \\\eOH beginning-of-line
    \\\e[H beginning-of-line
    \\\e[200~ bracketed-paste-begin
    \\\C-i complete
    \\\eOF end-of-line
    \\\e[F end-of-line
    \\\eOC forward-char
    \\\e[C forward-char
    \\\C-s forward-search-history
    \\\e[1;3C forward-word
    \\\e[1;5C forward-word
    \\\e[3;5~ kill-word
    \\\C-n menu-complete
    \\\C-p menu-complete-backward
    \\\eOB next-history
    \\\e[B next-history
    \\\eOA previous-history
    \\\e[A previous-history
    \\\C-v quoted-insert
    \\\C-r reverse-search-history
    \\\C-t transpose-chars
    \\\C-u unix-line-discard
    \\\C-d vi-eof-maybe
    \\\e vi-movement-mode
    \\\C-_ vi-undo
    \\\C-w vi-unix-word-rubout
    \\\C-y yank
;

const vi_command_text =
    \\\C-g abort
    \\\C-j accept-line
    \\\C-m accept-line
    \\\C-h backward-char
    \\\eOD backward-char
    \\\e[D backward-char
    \\h backward-char
    \\\e[1;3D backward-word
    \\\e[1;5D backward-word
    \\* bash-vi-complete
    \\= bash-vi-complete
    \\\\ bash-vi-complete
    \\\eOH beginning-of-line
    \\\e[H beginning-of-line
    \\0 beginning-of-line
    \\\C-l clear-screen
    \\\eOF end-of-line
    \\\e[F end-of-line
    \\$ end-of-line
    \\\eOC forward-char
    \\\e[C forward-char
    \\  forward-char
    \\l forward-char
    \\\C-s forward-search-history
    \\\e[1;3C forward-word
    \\\e[1;5C forward-word
    \\# insert-comment
    \\\C-k kill-line
    \\\e[3;5~ kill-word
    \\\C-n next-history
    \\\eOB next-history
    \\\e[B next-history
    \\+ next-history
    \\j next-history
    \\\C-p previous-history
    \\\eOA previous-history
    \\\e[A previous-history
    \\- previous-history
    \\k previous-history
    \\\C-q quoted-insert
    \\\C-v quoted-insert
    \\\C-r reverse-search-history
    \\U revert-line
    \\\C-t transpose-chars
    \\\C-u unix-line-discard
    \\A vi-append-eol
    \\a vi-append-mode
    \\1 vi-arg-digit
    \\2 vi-arg-digit
    \\3 vi-arg-digit
    \\4 vi-arg-digit
    \\5 vi-arg-digit
    \\6 vi-arg-digit
    \\7 vi-arg-digit
    \\8 vi-arg-digit
    \\9 vi-arg-digit
    \\~ vi-change-case
    \\r vi-change-char
    \\C vi-change-to
    \\c vi-change-to
    \\, vi-char-search
    \\; vi-char-search
    \\F vi-char-search
    \\T vi-char-search
    \\f vi-char-search
    \\t vi-char-search
    \\| vi-column
    \\x vi-delete
    \\D vi-delete-to
    \\d vi-delete-to
    \\v vi-edit-and-execute-command
    \\E vi-end-word
    \\e vi-end-word
    \\\C-d vi-eof-maybe
    \\G vi-fetch-history
    \\^ vi-first-print
    \\` vi-goto-mark
    \\I vi-insert-beg
    \\i vi-insertion-mode
    \\% vi-match
    \\W vi-next-word
    \\w vi-next-word
    \\B vi-prev-word
    \\b vi-prev-word
    \\P vi-put
    \\p vi-put
    \\. vi-redo
    \\R vi-replace
    \\X vi-rubout
    \\/ vi-search
    \\? vi-search
    \\N vi-search-again
    \\n vi-search-again
    \\m vi-set-mark
    \\S vi-subst
    \\s vi-subst
    \\& vi-tilde-expand
    \\\C-_ vi-undo
    \\u vi-undo
    \\\C-w vi-unix-word-rubout
    \\_ vi-yank-arg
    \\Y vi-yank-to
    \\y vi-yank-to
    \\\C-y yank
;
