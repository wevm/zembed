//! Stands in for `BLOOD_WASM_LD` in the build of `zembed-cell.wasm`. It links twice around a second
//! optimization of the whole program, and edits LLVM's text in between. Blood's compiler does not do
//! these three things for a 32-bit Wasm target yet, and each edit keeps the program's meaning:
//!
//! - **Pairs return without memory.** Wasm functions return one value here, so LLVM returns a
//!   `{ i64, i64 }` through a stack slot. The callee writes the second word to the Wasm global
//!   `blood_second` just before it returns, and each caller reads it just after the call.
//!   LLVM's own answer, the `experimental-mv` ABI, miscompiles (`digit` in `selfTest` is the case).
//! - **Small integers cross calls extended.** Every `fastcc` argument and result of `i1`, `i8`, and
//!   `i16` is `zeroext`, so the callee does not mask it again.
//! - **A copied static buffer keeps its header in place.** `__blood_buf_cow` takes the address of a
//!   header. Blood copies the header to a stack slot around each call, about 45 bytes of code, where
//!   the header's own address does.
//!
//! The fourth edit is a choice of speed. `--opt z` ignores `@inline(always)` in the interpreter's
//! dispatch loop too, where five small calls then cost more than an instruction does. The functions
//! in `loop` compile without `minsize`, and inline their calls of `inlined`.
//!
//! The fifth edit drops the wait for a lock. A module has one thread, so a lock that is held when it is
//! asked for never opens. `mutex_lock_slow_inner` of Blood's std traps instead of parking the thread,
//! which leaves out its scheduler, 38 KB of the runtime core.
//!
//! `ZEMBED_LINK_EXPORTS` names a file with one export a line. The module exports those functions and
//! no other, so the optimizer drops what only Blood's own exports reach, such as the last trap's
//! record. `ZEMBED_LINK_EXTRA` names bitcode that links with the program.
//!
//! It gives the module the 16 MiB stack that `cellWasm` in `build.zig` gives the Zig module, since
//! `ld_flags` admits no stack size. `link --self-test` runs each edit on a small module.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const features = "+simd128,+bulk-memory,+mutable-globals,+sign-ext,+nontrapping-fptoint";
const pair = "{ i64, i64 }";
const second = "@blood_second";
const stack = "stack-size=16777216";

/// The dispatch loop of `blood/js/run/run.blood`.
const loop = [_][]const u8{ "run.run", "run.run_frames", "run.step_once", "run.step" };
const inlined = [_][]const u8{ "run.step_once", "run.current", "Vm.frame", "Op.info" };

const Tools = struct {
    init: std.process.Init,
    arena: Allocator,
    bin: []const u8,
    work: []const u8,

    fn path(tools: *const Tools, name: []const u8) ![]const u8 {
        return tools.arena.print("{s}/{s}", .{ tools.work, name });
    }

    fn run(tools: *const Tools, name: []const u8, args: []const []const u8) !void {
        assert(name.len != 0);
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(tools.arena, try tools.arena.print("{s}/{s}", .{ tools.bin, name }));
        try argv.appendSlice(tools.arena, args);
        var child = try std.process.spawn(tools.init.io, .{ .argv = argv.items });
        const term = try child.wait(tools.init.io);
        switch (term) {
            .exited => |code| if (code == 0) return,
            else => {},
        }
        std.debug.print("link: {s} failed\n", .{name});
        return error.ToolFailed;
    }

    fn read(tools: *const Tools, name: []const u8) ![]const u8 {
        const limit: std.Io.Limit = .limited(256 << 20);
        return std.Io.Dir.cwd().readFileAlloc(tools.init.io, name, tools.arena, limit);
    }

    fn write(tools: *const Tools, name: []const u8, data: []const u8) !void {
        assert(data.len != 0);
        try std.Io.Dir.cwd().writeFile(tools.init.io, .{ .sub_path = name, .data = data });
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const work = init.environ_map.get("ZEMBED_LINK_DIR") orelse return error.MissingLinkDir;
    const tools: Tools = .{
        .init = init,
        .arena = arena,
        .bin = init.environ_map.get("ZEMBED_LLVM_BIN") orelse "/usr/lib/llvm-22/bin",
        .work = work,
    };
    if (args.len == 2 and std.mem.eql(u8, args[1], "--self-test")) return selfTest(&tools);
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--version")) return tools.run("wasm-ld", args[1..]);
    }
    try link(&tools, try expand(&tools, args[1..]));
}

/// `args` with each `@FILE` replaced by the arguments of that response file, one a line.
fn expand(tools: *const Tools, args: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (args) |arg| {
        if (!std.mem.startsWith(u8, arg, "@")) {
            try out.append(tools.arena, arg);
            continue;
        }
        var lines = std.mem.tokenizeScalar(u8, try tools.read(arg[1..]), '\n');
        while (lines.next()) |line| try out.append(tools.arena, std.mem.trim(u8, line, "\"' "));
    }
    return out.items;
}

fn link(tools: *const Tools, args: []const []const u8) !void {
    try tools.write(try tools.path("arguments"), try std.mem.join(tools.arena, "\n", args));
    var bitcode: std.ArrayList([]const u8) = .empty;
    var rest: std.ArrayList([]const u8) = .empty;
    var output: ?[]const u8 = null;
    var index: u32 = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "-o")) {
            index += 1;
            output = args[index];
        } else if (std.mem.eql(u8, arg, "--strip-all")) {
            // `wasm-opt` strips the names after `ZEMBED_RAW` keeps a copy with them.
        } else if (try isBitcode(tools, arg)) {
            try bitcode.append(tools.arena, arg);
        } else try rest.append(tools.arena, arg);
    }
    // Zig's module exports its stack pointer, so this one does too.
    try rest.appendSlice(tools.arena, &.{ "-z", stack, "--export=__stack_pointer" });
    if (tools.init.environ_map.get("ZEMBED_LINK_EXTRA")) |extra| try bitcode.append(tools.arena, extra);
    const listed = tools.init.environ_map.get("ZEMBED_LINK_EXPORTS") orelse return error.MissingExports;
    const exports = try tools.read(listed);
    var names = std.mem.tokenizeScalar(u8, exports, '\n');
    while (names.next()) |name| try rest.append(tools.arena, try tools.arena.print("--export={s}", .{name}));
    if (bitcode.items.len == 0) return error.NoBitcode;
    const out = output orelse return error.NoOutput;

    const joined = try tools.path("joined.ll");
    const text = try tools.path("edited.ll");
    const edited = try tools.path("edited.bc");
    try tools.run("llvm-link", try concat(tools, &.{ "-S", "-o", joined }, bitcode.items));
    _ = try editText(tools, joined, text, hideExports);
    if (try editText(tools, text, text, inlineLoop) == 0) return error.NoLoop;
    _ = try editText(tools, text, text, dropWaits);
    const headers = try editText(tools, text, text, keepHeaders);
    try tools.run("llvm-as", &.{ text, "-o", edited });

    // The first link optimizes the program with only its exports visible, and saves that module.
    const first = try tools.path("first.wasm");
    try tools.run("wasm-ld", try concat(tools, rest.items, &.{ edited, "--save-temps", "-o", first }));
    const whole = try tools.path("first.wasm.0.4.opt.bc");
    const small = try tools.path("small.ll");
    const passes = "-passes=default<Oz>,mergefunc";
    try tools.run("opt", &.{ whole, "-S", passes, "-o", small });
    const calls = try editText(tools, small, small, passPairs);
    const object = try tools.path("small.o");
    // `mergeicmps` crashes when the module defines a `memcmp` of another type than C's.
    try tools.run("llc", &.{
        "-O2", "--disable-mergeicmps", "-filetype=obj", "-function-sections", "-data-sections", "-mattr=" ++ features,
        small, "-o",                   object,
    });
    try tools.run("wasm-ld", try concat(tools, rest.items, &.{ object, "-o", out }));
    std.debug.print("link: {d} headers kept in place, {d} pairs returned\n", .{ headers, calls });
}

fn concat(tools: *const Tools, a: []const []const u8, b: []const []const u8) ![]const []const u8 {
    return std.mem.concat(tools.arena, []const u8, &.{ a, b });
}

fn isBitcode(tools: *const Tools, name: []const u8) !bool {
    if (name.len == 0 or name[0] == '-') return false;
    const file = std.Io.Dir.cwd().openFile(tools.init.io, name, .{}) catch return false;
    defer file.close(tools.init.io);
    var magic: [4]u8 = undefined;
    const count = file.readPositionalAll(tools.init.io, &magic, 0) catch return false;
    return count == 4 and std.mem.eql(u8, &magic, "BC\xc0\xde");
}

/// Makes the function that waits for a lock trap. Returns the functions changed.
fn dropWaits(_: Allocator, text: []const u8, w: *Writer) !u32 {
    var changed: u32 = 0;
    var inside = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (inside) {
            inside = !std.mem.eql(u8, line, "}");
            continue;
        }
        try w.print("{s}\n", .{line});
        if (!std.mem.startsWith(u8, line, "define ")) continue;
        if (std.mem.indexOf(u8, line, "@\"blood$std.sync.mutex_lock_slow_inner$") == null) continue;
        assert(std.mem.endsWith(u8, line, "{"));
        try w.writeAll("  call void @llvm.trap()\n  unreachable\n}\n");
        inside = true;
        changed += 1;
    }
    const known = std.mem.indexOf(u8, text, "\ndeclare void @llvm.trap()") != null;
    if (changed != 0 and !known) try w.writeAll("declare void @llvm.trap()\n");
    return changed;
}

/// Writes the text of `from` to `to`, edited.
fn editText(tools: *const Tools, from: []const u8, to: []const u8, comptime edit: anytype) !u32 {
    const text = try tools.read(from);
    var out: Writer.Allocating = try .initCapacity(tools.arena, text.len + text.len / 4);
    const count = try edit(tools.arena, text, &out.writer);
    try tools.write(to, out.written());
    return count;
}

/// Removes the marks that export a function, since the command line names every export. Returns the
/// marks removed.
fn hideExports(_: Allocator, text: []const u8, w: *Writer) !u32 {
    const mark = "\"wasm-export-name\"=\"";
    var removed: u32 = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "@llvm.used = ")) continue;
        var rest = line;
        while (std.mem.indexOf(u8, rest, mark)) |at| {
            const end = std.mem.indexOfScalarPos(u8, rest, at + mark.len, '"') orelse return error.UnreadableExport;
            try w.writeAll(rest[0..at]);
            rest = rest[end + 1 ..];
            removed += 1;
        }
        try w.print("{s}\n", .{rest});
    }
    return removed;
}

/// Compiles the functions of `loop` for speed. Returns the calls it inlines.
fn inlineLoop(arena: Allocator, text: []const u8, w: *Writer) !u32 {
    var groups: std.StringHashMapUnmanaged(void) = .empty;
    var inside = false;
    var calls: u32 = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "define ")) {
            inside = isOneOf(line, &loop);
            if (inside) {
                const at = std.mem.lastIndexOf(u8, line, ") ") orelse return error.UnreadableFunction;
                const mark = std.mem.indexOfPos(u8, line, at, " #") orelse return error.UnreadableFunction;
                const end = std.mem.indexOfScalarPos(u8, line, mark + 1, ' ') orelse return error.UnreadableFunction;
                try groups.put(arena, line[mark + 2 .. end], {});
                try w.print("{s} #{s}{s}{s}\n", .{ line[0..mark], fast, line[mark + 2 .. end], line[end..] });
                continue;
            }
        }
        if (inside and std.mem.indexOf(u8, line, "call ") != null and isOneOf(line, &inlined)) {
            const open = argumentsAt(line, std.mem.indexOf(u8, line, "@\"").?) orelse return error.UnreadableCall;
            const close = closing(line, open) orelse return error.UnreadableCall;
            try w.print("{s} alwaysinline{s}\n", .{ line[0 .. close + 1], line[close + 1 ..] });
            calls += 1;
            continue;
        }
        try w.print("{s}\n", .{line});
        const prefix = "attributes #";
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        const end = std.mem.indexOfScalar(u8, line, '=').?;
        if (!groups.contains(line[prefix.len .. end - 1])) continue;
        const large = try std.mem.replaceOwned(u8, arena, line[prefix.len..], "minsize ", "");
        const plain = try std.mem.replaceOwned(u8, arena, large, "optsize ", "");
        if (plain.len == line.len - prefix.len) return error.NoSizeAttribute;
        try w.print("{s}{s}{s}\n", .{ prefix, fast, plain });
    }
    return calls;
}

/// Starts the number of each attribute group `inlineLoop` adds.
const fast = "90000";

/// Whether the function a line defines or calls is one of `js_js`'s `names`.
fn isOneOf(line: []const u8, names: []const []const u8) bool {
    const mark = "@\"blood$js_js.";
    const at = (std.mem.indexOf(u8, line, mark) orelse return false) + mark.len;
    const end = std.mem.indexOfScalarPos(u8, line, at, '$') orelse return false;
    for (names) |name| if (std.mem.eql(u8, line[at..end], name)) return true;
    return false;
}

fn closing(line: []const u8, open: usize) ?usize {
    var depth: u32 = 0;
    for (line[open..], open..) |c, at| switch (c) {
        '(' => depth += 1,
        ')' => {
            depth -= 1;
            if (depth == 0) return at;
        },
        else => {},
    };
    return null;
}

/// Rewrites the returns, calls, and small integers of `fastcc` functions. Returns the calls changed.
fn passPairs(arena: Allocator, text: []const u8, w: *Writer) !u32 {
    var calls: u32 = 0;
    var serial: u32 = 0;
    var inside = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        // A function that writes the second word touches memory, whatever LLVM derived before.
        const line = try extend(arena, try withoutMemory(arena, raw));
        const heading = std.mem.startsWith(u8, line, "define ");
        if (heading) inside = false;
        if (heading and returnsPair(line)) {
            inside = true;
            try writeSwapped(w, line);
        } else if (std.mem.startsWith(u8, line, "declare ") and returnsPair(line)) {
            return error.UndefinedPairFunction;
        } else if (inside and std.mem.startsWith(u8, line, "  ret " ++ pair ++ " ")) {
            const value = bare(line["  ret ".len..]);
            serial += 1;
            try w.print("  %second_a{d} = extractvalue {s}, 0\n", .{ serial, value });
            try w.print("  %second_b{d} = extractvalue {s}, 1\n", .{ serial, value });
            try w.print("  store volatile i64 %second_b{d}, ptr addrspace(1) {s}\n", .{ serial, second });
            try w.print("  ret i64 %second_a{d}\n", .{serial});
        } else if (std.mem.indexOf(u8, line, "call fastcc ") != null and returnsPair(line)) {
            const equals = std.mem.indexOf(u8, line, " = ") orelse return error.UnusedPair;
            if (std.mem.indexOf(u8, line, "musttail") != null) return error.TailPair;
            serial += 1;
            calls += 1;
            try w.print("  %second_a{d} = ", .{serial});
            try writeSwapped(w, line[equals + 3 ..]);
            try w.print("  %second_b{d} = load volatile i64, ptr addrspace(1) {s}\n", .{ serial, second });
            try w.print("  %second_c{d} = insertvalue {s} poison, i64 %second_a{d}, 0\n", .{ serial, pair, serial });
            try w.print("{s} = insertvalue {s} %second_c{d}, i64 %second_b{d}, 1\n", .{
                line[0..equals], pair, serial, serial,
            });
        } else try w.print("{s}\n", .{line});
    }
    try w.print("{s} = internal addrspace(1) global i64 undef\n", .{second});
    return calls;
}

/// Whether a `fastcc` definition or call returns a pair.
fn returnsPair(line: []const u8) bool {
    const at = std.mem.indexOf(u8, line, "fastcc ") orelse return false;
    const kind = line[typeAt(line, at + "fastcc ".len)..];
    return std.mem.startsWith(u8, kind, pair ++ " @") or std.mem.startsWith(u8, kind, pair ++ " %");
}

fn writeSwapped(w: *Writer, line: []const u8) !void {
    const at = std.mem.indexOf(u8, line, pair).?;
    try w.print("{s}i64{s}\n", .{ line[0..at], line[at + pair.len ..] });
}

/// The offset of a result's type, after its attributes.
fn typeAt(line: []const u8, start: usize) usize {
    var at = start;
    while (true) {
        const word = line[at..][0 .. std.mem.indexOfAny(u8, line[at..], " (") orelse return at];
        const known = [_][]const u8{ "noundef", "nonnull", "noalias", "range", "zeroext", "align", "nofpclass", "dereferenceable" };
        for (known) |name| {
            if (std.mem.eql(u8, word, name)) break;
        } else return at;
        at += word.len;
        if (line[at] == '(') at += (std.mem.indexOfScalar(u8, line[at..], ')') orelse return at) + 1;
        if (std.mem.eql(u8, word, "align")) at += 1 + (std.mem.indexOfScalar(u8, line[at + 1 ..], ' ') orelse return at);
        at += 1;
    }
}

/// `line` with `zeroext` on each small integer that a `fastcc` function takes or returns.
fn extend(arena: Allocator, line: []const u8) ![]const u8 {
    const marker = std.mem.indexOf(u8, line, "fastcc ") orelse return line;
    if (std.mem.indexOf(u8, line[0..marker], "call ") == null and
        !std.mem.startsWith(u8, line, "define ") and !std.mem.startsWith(u8, line, "declare ")) return line;
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    const after = marker + "fastcc ".len;
    const kind = typeAt(line, after);
    try w.writeAll(line[0..after]);
    if (isSmall(line[kind..])) try w.writeAll("zeroext ");
    const open = argumentsAt(line, kind) orelse return error.UnreadableCall;
    try w.writeAll(line[after .. open + 1]);
    var depth: u32 = 1;
    var quoted = false;
    var at = open + 1;
    var fresh = true;
    while (at < line.len) : (at += 1) {
        const c = line[at];
        if (fresh and depth == 1 and c != ' ') {
            fresh = false;
            if (isSmall(line[at..])) {
                const end = at + std.mem.indexOfAny(u8, line[at..], " ,)").?;
                try w.print("{s} zeroext", .{line[at..end]});
                at = end - 1;
                continue;
            }
        }
        try w.writeByte(c);
        if (c == '"') quoted = !quoted;
        if (quoted) continue;
        switch (c) {
            '(', '{', '[', '<' => depth += 1,
            ')', '}', ']', '>' => depth -= 1,
            ',' => fresh = depth == 1,
            else => {},
        }
        if (depth == 0) break;
    }
    if (depth != 0) return error.UnreadableCall;
    try w.writeAll(line[at + 1 ..]);
    return out.written();
}

fn isSmall(text: []const u8) bool {
    for ([_][]const u8{ "i1", "i8", "i16" }) |name| {
        if (!std.mem.startsWith(u8, text, name) or text.len == name.len) continue;
        switch (text[name.len]) {
            ' ', ',', ')' => return true,
            else => {},
        }
    }
    return false;
}

/// The parenthesis that opens the arguments, after the callee's name.
fn argumentsAt(line: []const u8, start: usize) ?usize {
    var at = start;
    while (at < line.len and line[at] != '@' and line[at] != '%') at += 1;
    var quoted = false;
    while (at < line.len) : (at += 1) {
        if (line[at] == '"') quoted = !quoted;
        if (!quoted and line[at] == '(') return at;
    }
    return null;
}

fn withoutMemory(arena: Allocator, line: []const u8) ![]const u8 {
    const at = std.mem.indexOf(u8, line, " memory(") orelse return line;
    const end = at + (std.mem.indexOfScalar(u8, line[at..], ')') orelse return line) + 1;
    return arena.print("{s}{s}", .{ line[0..at], line[end..] });
}

/// `line` without the metadata at its end.
fn bare(line: []const u8) []const u8 {
    return line[0 .. std.mem.indexOf(u8, line, ", !") orelse line.len];
}

/// Points each `__blood_buf_cow` call at the header it replaces. Returns the calls changed.
fn keepHeaders(arena: Allocator, text: []const u8, w: *Writer) !u32 {
    var lines: std.ArrayList([]const u8) = .empty;
    var split = std.mem.splitScalar(u8, text, '\n');
    while (split.next()) |line| try lines.append(arena, line);
    var changed: u32 = 0;
    var from: usize = 0;
    var slots: std.StringHashMapUnmanaged(Field) = .empty;
    for (lines.items, 0..) |line, at| {
        if (std.mem.startsWith(u8, line, "define ")) slots.clearRetainingCapacity();
        if (fieldOf(line)) |field| try slots.put(arena, nameOf(line), field);
        if (at < from or std.mem.indexOf(u8, line, " @__blood_buf_cow") == null) continue;
        const site = findSite(lines.items, at, &slots) orelse continue;
        assert(site.first >= from);
        for (lines.items[from..site.first]) |kept| try w.print("{s}\n", .{kept});
        try writeSite(arena, lines.items, &site, &slots, changed, w);
        changed += 1;
        from = site.last + 1;
    }
    for (lines.items[from..], from..) |kept, at| {
        try w.writeAll(kept);
        if (at + 1 != lines.items.len) try w.writeByte('\n');
    }
    return changed;
}

/// A pointer into a header: the header's name, and 8 or 16 for its length and capacity.
const Field = struct { base: []const u8, offset: []const u8 };

/// The lines from the first store into the slot to the store of the new header.
const Site = struct { first: usize, last: usize, slot: []const u8, place: []const u8 };

fn findSite(lines: []const []const u8, call: usize, slots: *std.StringHashMapUnmanaged(Field)) ?Site {
    const open = argumentsAt(lines[call], std.mem.indexOf(u8, lines[call], " @").?).?;
    const comma = std.mem.indexOfScalarPos(u8, lines[call], open, ',') orelse return null;
    const slot = lines[call][std.mem.lastIndexOfScalar(u8, lines[call][0..comma], ' ').? + 1 .. comma];
    if (slot[0] != '%') return null;
    var first = call;
    while (isStep(lines[first - 1], slot, slots)) first -= 1;
    var last = call + 1;
    while (isStep(lines[last], slot, slots)) last += 1;
    const prefix = "  store { ptr, i64, i64 } %";
    if (first == call or last == call + 1 or !std.mem.startsWith(u8, lines[last], prefix)) return null;
    const target = std.mem.indexOf(u8, lines[last], ", ptr ").? + ", ptr ".len;
    const place = lines[last][target..][0..std.mem.indexOfScalar(u8, lines[last][target..], ',').?];
    if (std.mem.eql(u8, place, slot)) return null;
    // The place must exist before the first line moves its header there.
    for (lines[first..last]) |line| if (std.mem.eql(u8, nameOf(line), place)) return null;
    return .{ .first = first, .last = last, .slot = slot, .place = place };
}

/// Whether a line only moves the header in and out of the slot.
fn isStep(line: []const u8, slot: []const u8, slots: *std.StringHashMapUnmanaged(Field)) bool {
    if (fieldOf(line)) |field| return std.mem.eql(u8, field.base, slot);
    if (std.mem.indexOf(u8, line, " = insertvalue { ptr, i64, i64 } ") != null) return true;
    if (std.mem.startsWith(u8, line, "  call void @llvm.lifetime.end.")) return true;
    const load = std.mem.indexOf(u8, line, " = load ") != null;
    if (!load and !std.mem.startsWith(u8, line, "  store ")) return false;
    const at = (std.mem.lastIndexOf(u8, bare(line), ", ptr ") orelse return false) + ", ptr ".len;
    const pointer = line[at..][0 .. std.mem.indexOfScalar(u8, line[at..], ',') orelse return false];
    if (std.mem.eql(u8, pointer, slot)) return true;
    const field = slots.get(pointer) orelse return false;
    return std.mem.eql(u8, field.base, slot);
}

fn fieldOf(line: []const u8) ?Field {
    const marker = " = getelementptr inbounds nuw i8, ptr ";
    const at = std.mem.indexOf(u8, line, marker) orelse return null;
    const base = line[at + marker.len ..];
    const comma = std.mem.indexOfScalar(u8, base, ',') orelse return null;
    const offset = bare(base[comma..]);
    if (!std.mem.eql(u8, offset, ", i32 8") and !std.mem.eql(u8, offset, ", i32 16")) return null;
    return .{ .base = base[0..comma], .offset = offset[", i32 ".len..] };
}

fn nameOf(line: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, line, " = ") orelse return "";
    return std.mem.trimStart(u8, line[0..at], " ");
}

fn writeSite(
    arena: Allocator,
    lines: []const []const u8,
    site: *const Site,
    slots: *std.StringHashMapUnmanaged(Field),
    serial: u32,
    w: *Writer,
) !void {
    assert(site.first < site.last);
    for ([_][]const u8{ "8", "16" }) |offset| {
        try w.print("  %kept{d}_{s} = getelementptr inbounds nuw i8, ptr {s}, i32 {s}\n", .{
            serial, offset, site.place, offset,
        });
    }
    for (lines[site.first..site.last]) |line| {
        const moves = std.mem.indexOf(u8, line, " = insertvalue ") == null and
            std.mem.indexOf(u8, line, "@llvm.lifetime.") == null and fieldOf(line) == null;
        if (!moves) {
            try w.print("{s}\n", .{line});
            continue;
        }
        // The pointer is the last word of a load or store, and the call's first argument.
        var plain = bare(line);
        const called = std.mem.indexOf(u8, plain, "@__blood_buf_cow") != null;
        const end = if (called)
            std.mem.indexOfScalarPos(u8, plain, argumentsAt(plain, std.mem.indexOf(u8, plain, " @").?).?, ',').?
        else
            std.mem.lastIndexOf(u8, plain, ", align ").?;
        const start = std.mem.lastIndexOfScalar(u8, plain[0..end], ' ').? + 1;
        const pointer = plain[start..end];
        const target = if (std.mem.eql(u8, pointer, site.slot))
            site.place
        else
            try arena.print("%kept{d}_{s}", .{ serial, slots.get(pointer).?.offset });
        if (called) plain = line;
        try w.print("{s}{s}{s}\n", .{ line[0..start], target, plain[end..] });
    }
}

/// Compares what the edited module returns with arithmetic that JavaScript does on its own.
const check =
    \\const { exports: e } = new WebAssembly.Instance(new WebAssembly.Module(
    \\  require("fs").readFileSync(process.argv[1])));
    \\const word = (n) => BigInt.asIntN(64, n), high = (a, b) => a ^ b;
    \\const equal = (a, b) => { if (a !== b) throw new Error(`${a} is not ${b}`); };
    \\for (const a of [0n, 1n, 1844674407370955162n, 5n << 60n, (1n << 64n) - 1n]) {
    \\  const low = BigInt.asUintN(64, a * 10n);
    \\  equal(e.digit(word(a)), word(high(a, 10n) + (low > 9223372036854775801n ? 1n : 0n)));
    \\  for (const b of [0n, 3n << 62n]) equal(e.mixed(word(a), word(b)), word(high(a, b) - high(b, 5n)));
    \\}
    \\for (let a = 0; a < 255; a++) equal(e.compare(a + 512), a > 200 ? 1 : 0);
    \\equal(e.moved(21n), 63n);
    \\let trapped = false;
    \\try { e.locked(1); } catch (error) { trapped = error instanceof WebAssembly.RuntimeError; }
    \\equal(trapped, true);
;

/// Runs both edits on `self.ll`, whose results are known.
fn selfTest(tools: *const Tools) !void {
    const source = try tools.path("self.ll");
    try tools.write(source, @embedFile("self.ll"));
    if (try editText(tools, source, source, dropWaits) != 1) return error.WaitNotDropped;
    if (try editText(tools, source, source, keepHeaders) != 1) return error.HeaderNotKept;
    const text = try tools.read(source);
    if (std.mem.indexOf(u8, text, "@__blood_buf_cow_test(ptr nonnull %place, ") == null) return error.HeaderNotKept;
    if (try editText(tools, source, source, passPairs) != 3) return error.PairNotReturned;
    const object = try tools.path("self.o");
    const module = try tools.path("self.wasm");
    try tools.run("llc", &.{ "-O2", "-filetype=obj", "-mattr=" ++ features, source, "-o", object });
    try tools.run("wasm-ld", &.{ object, "--no-entry", "--export-all", "-o", module });
    const result = try std.process.run(tools.arena, tools.init.io, .{
        .argv = &.{ "node", "-e", check, module },
    });
    if (result.term != .exited or result.term.exited != 0) {
        std.debug.print("{s}", .{result.stderr});
        return error.WrongResult;
    }
}
