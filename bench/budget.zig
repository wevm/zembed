//! Checks file sizes against `bench/budgets.zon`: `budget BUDGETS (NAME PATH)...`. It prints
//! one line per file and fails when a file exceeds the budget its name selects.
const std = @import("std");
const assert = std.debug.assert;

const Budgets = struct {
    cell_bytes: u64,
    wasm_bytes: u64,
    typed_wasm_bytes: u64,
    fs_wasm_bytes: u64,
    store_wasm_bytes: u64,
    declarations_wasm_bytes: u64,
    sh_wasm_bytes: u64,
    intl_wasm_bytes: u64,
    core_wasm_bytes: u64,
    core_sh_wasm_bytes: u64,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 4 or args.len % 2 != 0) {
        std.debug.print("usage: budget BUDGETS (NAME PATH)...\n", .{});
        std.process.exit(2);
    }
    const text = try std.Io.Dir.cwd().readFileAllocOptions(
        io,
        args[1],
        arena,
        .limited(1 << 16),
        .of(u8),
        0,
    );
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const budgets = try std.zon.parse.fromSlice(Budgets, .{
        .gpa = init.gpa,
        .arena = arena,
        .source = text,
        .diagnostics = &diagnostics,
    });
    var over: u32 = 0;
    var i: u32 = 2;
    while (i < args.len) : (i += 2) {
        const size = (try std.Io.Dir.cwd().statFile(io, args[i + 1], .{})).size;
        const limit = if (std.mem.eql(u8, args[i], "cell_bytes"))
            budgets.cell_bytes
        else if (std.mem.eql(u8, args[i], "wasm_bytes"))
            budgets.wasm_bytes
        else if (std.mem.eql(u8, args[i], "typed_wasm_bytes"))
            budgets.typed_wasm_bytes
        else if (std.mem.eql(u8, args[i], "fs_wasm_bytes"))
            budgets.fs_wasm_bytes
        else if (std.mem.eql(u8, args[i], "store_wasm_bytes"))
            budgets.store_wasm_bytes
        else if (std.mem.eql(u8, args[i], "declarations_wasm_bytes"))
            budgets.declarations_wasm_bytes
        else if (std.mem.eql(u8, args[i], "sh_wasm_bytes"))
            budgets.sh_wasm_bytes
        else if (std.mem.eql(u8, args[i], "intl_wasm_bytes"))
            budgets.intl_wasm_bytes
        else if (std.mem.eql(u8, args[i], "core_wasm_bytes"))
            budgets.core_wasm_bytes
        else if (std.mem.eql(u8, args[i], "core_sh_wasm_bytes"))
            budgets.core_sh_wasm_bytes
        else
            return error.UnknownBudget;
        assert(limit > 0);
        std.debug.print("{s}: {d} bytes, budget {d}\n", .{ args[i], size, limit });
        if (size > limit) over += 1;
    }
    if (over > 0) std.process.exit(1);
}
