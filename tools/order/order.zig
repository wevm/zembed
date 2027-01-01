//! Writes `functions.txt`, the link order of the program `zembed-cell`: the functions that the
//! bench's scripts and a session with tool calls enter, those of every run first. The mark `*`
//! follows a function that takes a share of the time of a script or of a line of `natives.js`.
//! `size` beside this file compiles the others for size. A function that the present list marks
//! keeps its mark, since it may be fast only for having one: record a second time on a program built
//! with the new list. This needs Linux on x86-64 and static programs with symbols:
//!
//! (for app in zembed_cell cell_snap; do blood build src/apps/$app --release --symbols \
//!     --target x86_64-unknown-linux-musl -o /tmp/$app; done)
//! zig run tools/order/order.zig -- /tmp/zembed_cell /tmp/cell_snap
//!
//! With three programs and a folder it writes `library.txt`, the order and the marks of the C library. The
//! first program is `library.c` beside this file, and the others are the benchmarks of the shell and of
//! file calls, all on a library with symbols. `bench shells` leaves its scripts and files in the
//! folder. The library also takes the marks of `functions.txt`, so record that list first. Its own old
//! marks do not count, since each would stay after its function had cooled. After a change of many marks,
//! record a second time: Clang then inlines fewer functions into cold callers, and a function without
//! a place in the list costs each start a page fault:
//!
//! tools/images.sh realm esnext && ZEMBED_SYMBOLS=1 tools/release.sh x86_64-unknown-linux-gnu /tmp/library.a
//! cc -O1 -no-pie -Iinclude tools/order/library.c /tmp/library.a -lm -lpthread -o /tmp/library
//! (cd bindings/zig && zig build bench-shell-host bench-files -Dcpu=baseline -Doptimize=ReleaseSafe \
//!     -Dlibrary=/tmp/library.a --prefix /tmp/hosts)
//! bench/programs.sh /tmp/programs cells
//! /tmp/programs/bench shells --zembed /tmp/hosts/bin/bench-shell-host --rounds 1 --scratch /tmp/shells
//! zig run tools/order/order.zig -- /tmp/library /tmp/hosts/bin/bench-shell-host \
//!     /tmp/hosts/bin/bench-files /tmp/shells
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
/// With `bytes`, a function of N bytes needs N/`bytes` of the samples too. `exits` lets a script end with a
/// status of its own.
const Sampling = struct { samples: u32, share: u32, bytes: ?u64 = null, exits: bool = false };
const bench: Sampling = .{ .samples = 10_000, .share = 1000 };
/// The bench is what must not slow down. Elsewhere only the loops matter, which the compiler unrolls
/// and turns into vectors for speed and not for size.
const natives: Sampling = .{ .samples = 1000, .share = 50 };
/// The library's scripts spread their time over many more functions, so a small one stays fast for little
/// time and a large one has to earn its bytes. The rest takes under 1% of a suite's time.
const calls: Sampling = .{ .samples = 20_000, .share = 4000, .bytes = 2_000_000 };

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

/// What `library.c` does besides one script: file calls, checkpoints in each language, a session, a
/// store, and a cell that calls the other interpreters.
const services = [_][2][:0]const u8{
    .{ "fs", "" },
    .{ "save-js", "const m = new Map; for (let i = 0; i < 500; i++) m.set('k' + i, { i, s: 'item ' + i }); const a = await tools.ext.run('x'); await tools.fs.writeFile('/work/x', a); return a + m.size" },
    .{ "save-sh", "for i in 1 2 3; do echo $i > f$i; done; x=$(hand status); echo $x > f; cat f f1" },
    .{ "save-py", "d = {str(i): [i] for i in range(500)}\na = tools.ext.run('x')\nprint(a, len(d))" },
    .{ "session", "globalThis.n = (globalThis.n ?? 0) + 1; await tools.fs.writeFile('/work/n', 'n'.repeat(n)); return n" },
    .{ "store", "const n = await tools.fs.readFile('/work/n', 'utf8').catch(() => ''); await tools.fs.writeFile('/work/n', n + 'n'); return n" },
    .{ "js", "await tools.fs.writeFile('/work/a', 'hi'); const a = await tools.sh.exec('cat /work/a; python3 -c \"print(1)\"'); const b = await tools.py.exec('print(2)'); return a.stdout + b.stdout" },
};
const Function = struct {
    at: u64,
    size: u64,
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
    if (args.len == 5) return library(init, arena, args[1], args[2..5]);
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
    try marksOf(arena, try dir.readFileAlloc(init.io, output, arena, .unlimited), &fast);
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

/// Writes the order of the C library and its marks. `others` are the host of the shell's benchmark, the
/// benchmark of file calls, and the folder that holds the first one's scripts and files.
fn library(init: std.process.Init, arena: std.mem.Allocator, program: [:0]const u8, others: []const [:0]const u8) !void {
    const dir = std.Io.Dir.cwd();
    const functions = try symbols(arena, try dir.readFileAlloc(init.io, program, arena, .unlimited));
    const host = try symbols(arena, try dir.readFileAlloc(init.io, others[0], arena, .unlimited));
    const volume = try symbols(arena, try dir.readFileAlloc(init.io, others[1], arena, .unlimited));
    var place: u32 = 0;
    var index: u32 = 0;
    for (services) |service| {
        try trace(functions, &.{ program, service[0], service[1], null }, "", index, &place);
        try sample(functions, &.{ program, service[0], service[1], "20", null }, "", calls);
        std.log.info("{s}", .{service[0]});
        index += 1;
    }
    const shells = try scriptsOf(init, arena, "bench/shells/cases.txt");
    const suites = [_]struct { language: [:0]const u8, scripts: []const Script, sampling: ?Sampling }{
        // The shell's host below mounts the files that a script reads.
        .{ .language = "sh", .scripts = shells, .sampling = null },
        .{ .language = "py", .scripts = try filesOf(init, arena, "bench/python/workloads"), .sampling = calls },
        .{ .language = "js", .scripts = try scriptsOf(init, arena, workloads), .sampling = calls },
    };
    for (suites) |suite| for (suite.scripts) |script| {
        const command: Command = &.{ program, suite.language, try arena.dupeSentinel(u8, script.source, 0), null };
        try trace(functions, command, "", index, &place);
        if (suite.sampling) |how| try sample(functions, command, "", how);
        std.log.info("{s} {s}", .{ suite.language, script.name });
        index += 1;
    };
    var lines = std.mem.tokenizeScalar(u8, try dir.readFileAlloc(init.io, "tools/order/natives.js", arena, .unlimited), '\n');
    while (lines.next()) |source| {
        if (std.mem.startsWith(u8, source, "//")) continue;
        try sample(functions, &.{ program, "js", try arena.dupeSentinel(u8, source, 0), null }, "", calls);
    }

    for (shells) |script| {
        const path = try std.fmt.allocPrintSentinel(arena, "{s}/scripts/{s}", .{ others[2], script.name }, 0);
        const files = try std.fmt.allocPrintSentinel(arena, "{s}/fixture", .{others[2]}, 0);
        var how = calls;
        how.exits = true;
        try sample(host, &.{ others[0], if (script.files) files else "-", path, "/dev/null", "20", null }, "", how);
        std.log.info("host {s}", .{script.name});
    }
    try sample(volume, &.{ others[1], null }, "", calls);

    const list = "tools/order/library.txt";
    var fast: std.StringHashMapUnmanaged(void) = .empty;
    try marksOf(arena, try dir.readFileAlloc(init.io, output, arena, .unlimited), &fast);
    std.mem.sort(Function, functions, {}, Function.sooner);
    for ([_][]const Function{ functions, host, volume }) |found| for (found) |f| {
        if (f.fast) try fast.put(arena, stem(cored(f.name)), {});
    };
    var out: std.Io.Writer.Allocating = .init(arena);
    var listed: std.StringHashMapUnmanaged(void) = .empty;
    for (functions) |f| {
        // The C library and the test program are no part of the library.
        if (std.mem.indexOf(u8, f.name, "blood") == null and !std.mem.startsWith(u8, f.name, "z")) continue;
        // `release.sh` orders the functions before it renames those that no host calls.
        const name = stem(cored(f.name));
        if (f.runs == 0 and !fast.contains(name)) continue;
        const entry = try listed.getOrPut(arena, name);
        if (!entry.found_existing) try out.writer.print("{s}{s}\n", .{ name, if (fast.contains(name)) " *" else "" });
    }
    try dir.writeFile(init.io, .{ .sub_path = list, .data = out.written() });
}

fn cored(name: []const u8) []const u8 {
    return std.mem.cutPrefix(u8, name, "zembedcore.") orelse name;
}

/// Adds the functions that `list` marks.
fn marksOf(arena: std.mem.Allocator, list: []const u8, fast: *std.StringHashMapUnmanaged(void)) !void {
    var lines = std.mem.tokenizeScalar(u8, list, '\n');
    while (lines.next()) |line| {
        if (std.mem.endsWith(u8, line, " *")) try fast.put(arena, line[0 .. line.len - 2], {});
    }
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

/// `files` says that the case reads the tree of `bench shells`.
const Script = struct { name: []const u8, source: []const u8, files: bool = false };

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
        var files = false;
        while (lines.peek()) |line| {
            if (!std.mem.startsWith(u8, line, "## ")) break;
            _ = lines.next();
            if (std.mem.eql(u8, line, "## fixture: repo")) files = true;
            const file = std.mem.cutPrefix(u8, line, "## file: ") orelse continue;
            const beside = try std.fs.path.join(arena, &.{ std.fs.path.dirname(path).?, file });
            source = try std.Io.Dir.cwd().readFileAlloc(init.io, beside, arena, .unlimited);
        }
        try list.append(arena, .{ .name = name, .source = source orelse std.mem.trimEnd(u8, lines.rest(), "\n"), .files = files });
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
            try list.append(arena, .{ .at = symbol.st_value, .size = symbol.st_size, .name = std.mem.sliceTo(names[symbol.st_name..], 0) });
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
                if (status & 0x7F != 0 or (status != 0 and !how.exits)) return error.ScriptFailed;
                break;
            }
            const names = around(functions, (try registersOf(pid))[rip]);
            for (names) |*f| f.found += 1;
            total += 1;
        }
    }
    for (functions) |*f| {
        const earned = if (how.bytes) |bytes| f.found * bytes >= total * f.size else true;
        if (earned and f.found >= total / how.share) f.fast = true;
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
