//! Writes `functions.txt`, the link order of the program `zembed-cell`: the functions that the
//! bench's scripts and a session with tool calls enter, those of every run first. The mark `*`
//! follows a function that takes a share of the time of a script or of a line of `natives.js`.
//! `clang` beside this file compiles the others for size. A function that the present list marks
//! keeps its mark, since it may be fast only for having one: record a second time on a program built
//! with the new list. This needs Linux on x86-64 and static programs with symbols:
//!
//! (for app in zembed_cell cell_snap; do blood build src/apps/$app --release --symbols \
//!     --target x86_64-unknown-linux-musl -o /tmp/$app; done)
//! zig run tools/order/order.zig -- /tmp/zembed_cell /tmp/cell_snap
//!
//! With one program it writes `library.txt`, the order of the C library, from the shell's, Python's and
//! the cell's bench scripts. The program is `library.c` beside this file on a library with symbols:
//!
//! tools/images.sh realm esnext && ZEMBED_SYMBOLS=1 tools/release.sh x86_64-unknown-linux-gnu /tmp/library.a
//! cc -O1 -no-pie -Iinclude tools/order/library.c /tmp/library.a -lm -lpthread -o /tmp/library
//! zig run tools/order/order.zig -- /tmp/library
//!
//! Each function of the program starts with a breakpoint, which its first call removes, so a
//! script runs at nearly its own speed. A sampling profiler misses what runs once, so it only
//! sets the marks. The scripts come from `bench/workloads.txt`, so this runs at the repository's root.
const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;

const output = "tools/order/functions.txt";
const workloads = "bench/workloads.txt";
const breakpoint: u8 = 0xCC;
/// Where `PTRACE_GETREGS` puts the instruction pointer on x86-64.
const rip = 16;
const sample_gap_ns = 50_000;
/// How many samples a script takes at least, and the part of them that makes a function fast.
const Sampling = struct { samples: u32, share: u32 };
const bench: Sampling = .{ .samples = 10_000, .share = 1000 };
/// The bench is what must not slow down. Elsewhere only the loops matter, which the compiler unrolls
/// and turns into vectors for speed and not for size.
const natives: Sampling = .{ .samples = 1000, .share = 50 };

/// What the scripts leave out: stored values, a second cell in the same process, a yield, and tool
/// calls in turn, at once and failed. The answers can wait in the input, since a cell numbers its
/// calls from 1.
const session =
    \\{"id":"s","source":"let s = 0; for (let i = 1; i <= 3; i++) { const v = await tools.t({ i }); s += i * v.i } store('v', s)","context":"{\"stored\":[],\"room\":1048576}"}
    \\{"id":"s","call":1,"value":{"i":1},"failed":false}
    \\{"id":"s","call":2,"value":{"i":2},"failed":false}
    \\{"id":"s","call":3,"value":{"i":3},"failed":false}
    \\{"id":"s","source":"const a = [1, 2, 3].map(i => tools.t({ i })); const b = await Promise.allSettled(a); text(b.map(x => x.status)); yield_control(); store('v', load('v') + 1)","context":"{\"stored\":[{\"key\":\"v\",\"value\":\"14\"}],\"room\":1048576}"}
    \\{"id":"s","call":3,"value":{"i":3},"failed":false}
    \\{"id":"s","call":2,"value":"no","failed":true}
    \\{"id":"s","call":1,"value":{"i":1},"failed":false}
    \\
;

/// What `cell-snap` writes to a snapshot and thaws, where the time goes to the heap's checks.
const snapshot =
    \\const data = []
    \\for (let i = 0; i < 20000; i++) data.push({ i, s: 'item ' + i })
    \\const names = new Map(data.map(x => [x.s, () => x.i]))
    \\const v = await tools.wait(1)
    \\text(data.length + names.size + v)
;
const scratch = "/tmp/zembed-order";

const Function = struct {
    at: u64,
    name: []const u8,
    byte: u8 = 0,
    /// How many runs entered it, and the last one that did.
    runs: u32 = 0,
    last: u32 = std.math.maxInt(u32),
    /// Its place among the first calls of all runs.
    place: u32 = 0,
    /// The samples of the present script that found it, and whether some script made it fast.
    found: u32 = 0,
    fast: bool = false,

    fn before(_: void, a: Function, b: Function) bool {
        return a.at < b.at;
    }

    /// What every run enters comes first, which is what starts a cell. The order of the first
    /// calls keeps the callers near what they call.
    fn sooner(_: void, a: Function, b: Function) bool {
        if (a.runs != b.runs) return a.runs > b.runs;
        return a.place < b.place;
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 2) return library(init, arena, args[1]);
    if (args.len != 3) return error.InvalidArguments;
    const cell: Command = &.{ args[1], null };
    const image = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .unlimited);
    const functions = try symbols(arena, image);
    var place: u32 = 0;
    const cases = try scriptsOf(init, arena, workloads);
    for (cases, 0..) |script, i| {
        const request = try std.fmt.allocPrint(arena, "{f}\n", .{std.json.fmt(.{ .id = "c0", .source = script.source }, .{})});
        try trace(functions, cell, request, @intCast(i), &place);
        try sample(functions, cell, request, bench);
        std.log.info("{s}", .{script.name});
    }
    try trace(functions, cell, session, @intCast(cases.len), &place);
    try sample(functions, cell, session, bench);
    const list = try std.Io.Dir.cwd().readFileAlloc(init.io, "tools/order/natives.js", arena, .unlimited);
    var scripts = std.mem.tokenizeScalar(u8, list, '\n');
    while (scripts.next()) |source| {
        if (std.mem.startsWith(u8, source, "//")) continue;
        const request = try std.fmt.allocPrint(arena, "{f}\n", .{std.json.fmt(.{ .id = "c0", .source = source }, .{})});
        try sample(functions, cell, request, natives);
    }

    const dir = std.Io.Dir.cwd();
    try dir.writeFile(init.io, .{ .sub_path = scratch ++ ".js", .data = snapshot });
    const others = try symbols(arena, try dir.readFileAlloc(init.io, args[2], arena, .unlimited));
    try sample(others, &.{ args[2], "write", scratch ++ ".js", scratch ++ ".snap", null }, "", bench);
    try sample(others, &.{ args[2], "resume", scratch ++ ".snap", null }, "", bench);

    var fast: std.StringHashMapUnmanaged(void) = .empty;
    const present = try dir.readFileAlloc(init.io, output, arena, .unlimited);
    var lines = std.mem.tokenizeScalar(u8, present, '\n');
    while (lines.next()) |line| {
        if (std.mem.endsWith(u8, line, " *")) try fast.put(arena, line[0 .. line.len - 2], {});
    }
    // Functions that share a stem share its mark.
    std.mem.sort(Function, functions, {}, Function.sooner);
    const all = try std.mem.concat(arena, Function, &.{ functions, others });
    for (all) |f| {
        if (f.fast) try fast.put(arena, stem(f.name), {});
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    var listed: std.StringHashMapUnmanaged(void) = .empty;
    for (all) |f| {
        const name = stem(f.name);
        if (f.runs == 0 and !fast.contains(name)) continue;
        const entry = try listed.getOrPut(arena, name);
        if (!entry.found_existing) try out.writer.print("{s}{s}\n", .{ name, if (fast.contains(name)) " *" else "" });
    }
    try dir.writeFile(init.io, .{ .sub_path = output, .data = out.written() });
}

/// Writes the order of the C library, which no mark follows: every function of it compiles for speed.
fn library(init: std.process.Init, arena: std.mem.Allocator, program: [:0]const u8) !void {
    const dir = std.Io.Dir.cwd();
    const functions = try symbols(arena, try dir.readFileAlloc(init.io, program, arena, .unlimited));
    var place: u32 = 0;
    var index: u32 = 0;
    try trace(functions, &.{ program, "fs", "", null }, "", index, &place);
    const suites = [_]struct { language: [:0]const u8, scripts: []const Script }{
        .{ .language = "sh", .scripts = try scriptsOf(init, arena, "bench/shells/cases.txt") },
        .{ .language = "py", .scripts = try filesOf(init, arena, "bench/python/workloads") },
        .{ .language = "js", .scripts = try scriptsOf(init, arena, workloads) },
    };
    for (suites) |suite| for (suite.scripts) |script| {
        index += 1;
        try trace(functions, &.{ program, suite.language, try arena.dupeSentinel(u8, script.source, 0), null }, "", index, &place);
        std.log.info("{s} {s}", .{ suite.language, script.name });
    };
    std.mem.sort(Function, functions, {}, Function.sooner);
    var out: std.Io.Writer.Allocating = .init(arena);
    var listed: std.StringHashMapUnmanaged(void) = .empty;
    for (functions) |f| {
        if (f.runs == 0) break;
        // The C library and the test program are no part of the library.
        if (std.mem.indexOf(u8, f.name, "blood") == null and !std.mem.startsWith(u8, f.name, "z")) continue;
        // `release.sh` orders the functions before it renames those that no host calls.
        const name = stem(std.mem.cutPrefix(u8, f.name, "zembedcore.") orelse f.name);
        const entry = try listed.getOrPut(arena, name);
        if (!entry.found_existing) try out.writer.print("{s}\n", .{name});
    }
    try dir.writeFile(init.io, .{ .sub_path = "tools/order/library.txt", .data = out.written() });
}

/// Every file of the directory `path`, by name.
fn filesOf(init: std.process.Init, arena: std.mem.Allocator, path: []const u8) ![]const Script {
    var dir = try std.Io.Dir.cwd().openDir(init.io, path, .{ .iterate = true });
    defer dir.close(init.io);
    var list: std.ArrayList(Script) = .empty;
    var entries = dir.iterate();
    while (try entries.next(init.io)) |entry| {
        const source = try dir.readFileAlloc(init.io, entry.name, arena, .unlimited);
        try list.append(arena, .{ .name = try arena.dupe(u8, entry.name), .source = source });
    }
    std.mem.sort(Script, list.items, {}, struct {
        fn before(_: void, a: Script, b: Script) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.before);
    return list.items;
}

const Script = struct { name: []const u8, source: []const u8 };

/// The cases of `workloads`, as `bench cells` reads them (src/apps/bench/text.blood): the lines
/// `## KEY: VALUE` after `## case: NAME`, then the source, or a file beside it that `file` names.
fn scriptsOf(init: std.process.Init, arena: std.mem.Allocator, path: []const u8) ![]const Script {
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .unlimited);
    var list: std.ArrayList(Script) = .empty;
    var blocks = std.mem.splitSequence(u8, text, "## case: ");
    _ = blocks.next();
    while (blocks.next()) |block| {
        var lines = std.mem.splitScalar(u8, block, '\n');
        const name = lines.first();
        var source: ?[]const u8 = null;
        while (lines.peek()) |line| {
            if (!std.mem.startsWith(u8, line, "## ")) break;
            _ = lines.next();
            const file = std.mem.cutPrefix(u8, line, "## file: ") orelse continue;
            const beside = try std.fs.path.join(arena, &.{ std.fs.path.dirname(path).?, file });
            source = try std.Io.Dir.cwd().readFileAlloc(init.io, beside, arena, .unlimited);
        }
        try list.append(arena, .{ .name = name, .source = source orelse std.mem.trimEnd(u8, lines.rest(), "\n") });
    }
    if (list.items.len == 0) return error.NoWorkloads;
    return list.items;
}

/// A symbol without the hashes Blood ends it in, as `clang` beside this file reads one.
fn stem(name: []const u8) []const u8 {
    var end = name.len;
    for ([_][]const u8{ "_$", "_" }) |marks| {
        const mark = std.mem.lastIndexOfAny(u8, name[0..end], marks) orelse break;
        if (mark + 1 == end) break;
        if (std.mem.indexOfNone(u8, name[mark + 1 .. end], "0123456789abcdef") == null) end = mark;
    }
    return name[0..end];
}

/// The program's functions by address. The linker folds equal functions into one address, and
/// which of them it keeps there is its choice, so each of their names stays.
fn symbols(arena: std.mem.Allocator, image: []const u8) ![]Function {
    const elf = std.elf;
    if (image.len < @sizeOf(elf.Elf64_Ehdr)) return error.NotAProgram;
    const head = std.mem.bytesToValue(elf.Elf64_Ehdr, image[0..@sizeOf(elf.Elf64_Ehdr)]);
    const sections = std.mem.bytesAsSlice(elf.Elf64_Shdr, image[head.e_shoff..][0 .. @as(usize, head.e_shnum) * @sizeOf(elf.Elf64_Shdr)]);
    var list: std.ArrayList(Function) = .empty;
    for (sections) |table| {
        if (table.sh_type != elf.SHT_SYMTAB) continue;
        const names = image[sections[table.sh_link].sh_offset..];
        for (std.mem.bytesAsSlice(elf.Elf64_Sym, image[table.sh_offset..][0..table.sh_size])) |symbol| {
            if (symbol.st_type() != elf.STT_FUNC or symbol.st_value == 0) continue;
            try list.append(arena, .{ .at = symbol.st_value, .name = std.mem.sliceTo(names[symbol.st_name..], 0) });
        }
    }
    std.mem.sort(Function, list.items, {}, Function.before);
    if (list.items.len == 0) return error.NoSymbols;
    return list.items;
}

fn check(rc: usize) !usize {
    if (linux.errno(rc) != .SUCCESS) return error.SystemCallFailed;
    return rc;
}

/// A program's path, its arguments, and a null.
const Command = [*:null]const ?[*:0]const u8;

/// Starts `command` on the input `request` and leaves it stopped before its first instruction.
fn start(command: Command, request: []const u8) !i32 {
    const input: i32 = @intCast(try check(linux.memfd_create("request", 0)));
    defer _ = linux.close(input);
    if (try check(linux.pwrite(input, request.ptr, request.len, 0)) != request.len) return error.ShortWrite;
    const sink: i32 = @intCast(try check(linux.open("/dev/null", .{ .ACCMODE = .WRONLY }, 0)));
    defer _ = linux.close(sink);

    const pid: i32 = @intCast(try check(linux.fork()));
    if (pid == 0) {
        _ = linux.dup2(input, 0);
        _ = linux.dup2(sink, 1);
        _ = linux.ptrace(linux.PTRACE.TRACEME, 0, 0, 0, 0);
        _ = linux.execve(command[0].?, command, &.{null});
        linux.exit_group(127);
    }
    var status: i32 = 0;
    _ = try check(linux.waitpid(pid, &status, 0));
    return pid;
}

/// Runs `command` on `request` until its runs hold enough samples, and marks the functions with a share of them.
fn sample(functions: []Function, command: Command, request: []const u8, how: Sampling) !void {
    for (functions) |*f| f.found = 0;
    var total: u32 = 0;
    while (total < how.samples) {
        const pid = try start(command, request);
        while (true) {
            _ = try check(linux.ptrace(linux.PTRACE.CONT, pid, 0, 0, 0));
            const gap: linux.timespec = .{ .sec = 0, .nsec = sample_gap_ns };
            _ = linux.nanosleep(&gap, null);
            // A program that has ended keeps its number until the wait below.
            _ = try check(linux.kill(pid, .STOP));
            var status: i32 = 0;
            _ = try check(linux.waitpid(pid, &status, 0));
            if (status & 0xFF != 0x7F) {
                if (status != 0) return error.ScriptFailed;
                break;
            }
            const names = around(functions, (try registersOf(pid))[rip]);
            for (names) |*f| f.found += 1;
            total += 1;
        }
    }
    for (functions) |*f| {
        if (f.found >= total / how.share) f.fast = true;
    }
}

fn registersOf(pid: i32) ![27]u64 {
    var registers: [27]u64 = undefined;
    _ = try check(linux.ptrace(linux.PTRACE.GETREGS, pid, 0, @intFromPtr(&registers), 0));
    return registers;
}

/// Runs `command` on `request` and counts run `index` for each function it enters.
fn trace(functions: []Function, command: Command, request: []const u8, index: u32, place: *u32) !void {
    const pid = try start(command, request);
    var status: i32 = 0;
    var name: [32]u8 = undefined;
    const memory: i32 = @intCast(try check(linux.open(try std.fmt.bufPrintSentinel(&name, "/proc/{d}/mem", .{pid}, 0), .{ .ACCMODE = .RDWR }, 0)));
    defer _ = linux.close(memory);
    for (functions, 0..) |*f, i| {
        if (i != 0 and functions[i - 1].at == f.at) continue;
        _ = try check(linux.pread(memory, @ptrCast(&f.byte), 1, @intCast(f.at)));
        assert(f.byte != breakpoint);
        _ = try check(linux.pwrite(memory, @ptrCast(&breakpoint), 1, @intCast(f.at)));
    }

    // Each stop removes a breakpoint or passes a signal on, and the program ends by itself.
    var signal: usize = 0;
    while (true) {
        _ = try check(linux.ptrace(linux.PTRACE.CONT, pid, 0, signal, 0));
        _ = try check(linux.waitpid(pid, &status, 0));
        if (status & 0xFF != 0x7F) break;
        signal = @intCast((status >> 8) & 0xFF);
        if (signal != @backingInt(linux.SIG.TRAP)) continue;
        signal = 0;
        var registers = try registersOf(pid);
        const names = at(functions, registers[rip] - 1);
        if (names.len == 0) return error.UnknownStop;
        _ = try check(linux.pwrite(memory, @ptrCast(&names[0].byte), 1, @intCast(names[0].at)));
        registers[rip] -= 1;
        _ = try check(linux.ptrace(linux.PTRACE.SETREGS, pid, 0, @intFromPtr(&registers), 0));
        for (names) |*f| {
            assert(f.last != index);
            if (f.runs == 0) f.place = place.*;
            f.runs += 1;
            f.last = index;
        }
        place.* += 1;
    }
    if (status != 0) return error.ScriptFailed;
}

/// The functions whose code holds `address`.
fn around(functions: []Function, address: u64) []Function {
    const after = std.sort.upperBound(Function, functions, address, struct {
        fn order(key: u64, f: Function) std.math.Order {
            return std.math.order(key, f.at);
        }
    }.order);
    return if (after == 0) functions[0..0] else at(functions, functions[after - 1].at);
}

/// The functions at `address`.
fn at(functions: []Function, address: u64) []Function {
    const from = std.sort.lowerBound(Function, functions, address, struct {
        fn order(key: u64, f: Function) std.math.Order {
            return std.math.order(key, f.at);
        }
    }.order);
    var end = from;
    while (end < functions.len and functions[end].at == address) end += 1;
    return functions[from..end];
}
