//! The Zig side of the Python port's comparison. `blood/apps/py_probe` is its twin, and both
//! write the same bytes for the same input.
//!
//! pyprobe compile PACK [START]   compiles each source of PACK and writes its code or its error
//!
//! A pack is a run of records: a mode byte (`m` module, `e` eval, `s` single), a `u32` length and
//! the source.
const std = @import("std");
const python = @import("python");
const compiler = python.compiler;
const Writer = std.Io.Writer;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var buffer: [1 << 16]u8 = undefined;
    var file = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &file.interface;
    const pack = try std.Io.Dir.cwd().readFileAlloc(init.io, args[2], init.arena.allocator(), .unlimited);
    var at: usize = 0;
    var index: usize = 0;
    // A record that stops the program is skipped by a second run from the record after it.
    const start = if (args.len > 3) try std.fmt.parseInt(usize, args[3], 10) else 0;
    var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    while (at < pack.len) : (index += 1) {
        const mode = pack[at];
        const len = std.mem.readInt(u32, pack[at + 1 ..][0..4], .little);
        const source = pack[at + 5 ..][0..len];
        at += 5 + len;
        if (index < start) continue;
        try out.print("# {d}\n", .{index});
        try out.flush();
        _ = scratch.reset(.retain_capacity);
        const a = scratch.allocator();
        var failure: compiler.Failure = .{};
        const outcome = switch (mode) {
            'e' => compiler.compileEval(a, source, &failure),
            's' => compiler.compileInteractive(a, source, &failure),
            else => compiler.compileModule(a, source, &failure),
        };
        if (outcome) |unit| {
            try dumpUnit(out, unit);
        } else |_| {
            try out.print("error {d} {d} {} {s}\n", .{ failure.line, failure.col, failure.indentation, failure.message });
        }
    }
    try out.flush();
}

fn texts(out: *Writer, name: []const u8, list: []const []const u8) !void {
    try out.print("{s}", .{name});
    for (list) |t| try out.print(" [{s}]", .{t});
    try out.writeByte('\n');
}

fn dumpUnit(out: *Writer, u: *const compiler.Unit) Writer.Error!void {
    try out.print("unit {s} {s} {d} {d} {d} {d} {d} {d} {d}\n", .{ u.name, u.qualname, u.flags, u.argcount, u.posonly, u.kwonly, u.first_line, u.stacksize, u.blocksize });
    try out.print("code {x}\n", .{u.bytecode});
    try texts(out, "names", u.names);
    try texts(out, "varnames", u.varnames);
    try texts(out, "cellvars", u.cellvars);
    try texts(out, "freevars", u.freevars);
    try out.writeAll("params");
    for (u.cell_params) |p| try out.print(" {d}", .{p});
    try out.writeAll("\nlines");
    for (u.lines) |l| try out.print(" {d}:{d}", .{ l.pc, l.line });
    try out.writeByte('\n');
    for (u.consts) |c| try dumpConst(out, c);
    try out.writeAll("end\n");
}

fn dumpConst(out: *Writer, c: compiler.Const) Writer.Error!void {
    switch (c) {
        .none, .true, .false, .ellipsis => try out.print("{s}\n", .{@tagName(c)}),
        .int => |t| try out.print("int {s}\n", .{t}),
        .float => |x| try out.print("float {x}\n", .{@as(u64, @bitCast(x))}),
        .imag => |x| try out.print("imag {x}\n", .{@as(u64, @bitCast(x))}),
        .str => |t| try out.print("str {x}\n", .{t}),
        .name => |t| try out.print("name {x}\n", .{t}),
        .bytes => |t| try out.print("bytes {x}\n", .{t}),
        .code => |u| try dumpUnit(out, u),
        .tuple => |items| {
            try out.print("tuple {d}\n", .{items.len});
            for (items) |item| try dumpConst(out, item);
        },
    }
}
