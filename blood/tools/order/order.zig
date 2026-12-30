//! Writes `functions.txt`, the link order of the program `zembed-cell`: the functions that the
//! bench's scripts and a session with tool calls enter, those of every run first. It needs Linux
//! on x86-64 and a static program with symbols:
//!
//! (cd blood && blood build apps/zembed_cell --release --symbols \
//!     --target x86_64-unknown-linux-musl -o /tmp/cell)
//! zig run --dep cells -Mroot=blood/tools/order/order.zig -Mcells=bench/cells.zig -- /tmp/cell
//!
//! Each function of the program starts with a breakpoint, which its first call removes, so a
//! script runs at nearly its own speed. A sampling profiler misses what runs once.
const std = @import("std");
const cells = @import("cells");
const assert = std.debug.assert;
const linux = std.os.linux;

const output = "blood/tools/order/functions.txt";
const breakpoint: u8 = 0xCC;
/// Where `PTRACE_GETREGS` puts the instruction pointer on x86-64.
const rip = 16;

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

const Function = struct {
    at: u64,
    name: []const u8,
    byte: u8 = 0,
    /// How many runs entered it, and the last one that did.
    runs: u32 = 0,
    last: u32 = std.math.maxInt(u32),
    /// Its place among the first calls of all runs.
    place: u32 = 0,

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
    if (args.len != 2) return error.InvalidArguments;
    const image = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .unlimited);
    const functions = try symbols(arena, image);
    var place: u32 = 0;
    for (cells.scripts, 0..) |script, i| {
        const request = try std.fmt.allocPrint(arena, "{f}\n", .{std.json.fmt(.{ .id = "c0", .source = script.source }, .{})});
        try trace(functions, args[1], request, @intCast(i), &place);
        std.log.info("{s}", .{script.name});
    }
    try trace(functions, args[1], session, cells.scripts.len, &place);

    std.mem.sort(Function, functions, {}, Function.sooner);
    var out: std.Io.Writer.Allocating = .init(arena);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (functions) |f| {
        if (f.runs == 0) break;
        const entry = try seen.getOrPut(arena, stem(f.name));
        if (!entry.found_existing) try out.writer.print("{s}\n", .{stem(f.name)});
    }
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = output, .data = out.written() });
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

/// Runs `request` on the program at `path` and counts run `index` for each function it enters.
fn trace(functions: []Function, path: [:0]const u8, request: []const u8, index: u32, place: *u32) !void {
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
        _ = linux.execve(path, &.{ path, null }, &.{null});
        linux.exit_group(127);
    }
    var status: i32 = 0;
    _ = try check(linux.waitpid(pid, &status, 0));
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
        var registers: [27]u64 = undefined;
        _ = try check(linux.ptrace(linux.PTRACE.GETREGS, pid, 0, @intFromPtr(&registers), 0));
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
