//! The Zig side of the Python port's comparison. `blood/apps/py_probe` is its twin, and both
//! write the same bytes for the same input.
//!
//! pyprobe compile PACK [START]   compiles each source of PACK and writes its code or its error
//! pyprobe run PACK START MEMORY FUEL SLICE [trace | dump]
//!     runs each module of PACK in slices and writes its status, its output, its fuel, the heap's top,
//!     the count of collections and a hash of the heap. `trace` writes the state after each slice, and
//!     `dump` writes the heap's bytes after the output.
//! pyprobe cases VOLUME CWD PACK START MEMORY FUEL SLICE full | plain
//!     runs each module of PACK as `run` does, on a host with the files of VOLUME and in the directory
//!     CWD, and writes a hash of the files it leaves. The first line of a record names its script.
//!     `plain` serves only the operations that every host has.
//! pyprobe image                  boots a machine and writes its startup image
//!
//! A pack is a run of records: a mode byte (`m` module, `e` eval, `s` single), a `u32` length and
//! the source.
const std = @import("std");
const python = @import("python");
const compiler = python.compiler;
const Host = @import("host.zig").Host;
const Writer = std.Io.Writer;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var buffer: [1 << 16]u8 = undefined;
    var file = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &file.interface;
    if (std.mem.eql(u8, args[1], "image")) return image(out);
    if (std.mem.eql(u8, args[1], "cases")) {
        const volume = try std.Io.Dir.cwd().readFileAlloc(init.io, args[2], init.arena.allocator(), .unlimited);
        const cases = try std.Io.Dir.cwd().readFileAlloc(init.io, args[4], init.arena.allocator(), .unlimited);
        const setting: Setting = .{ .volume = volume, .cwd = args[3], .full = std.mem.eql(u8, args[9], "full") };
        return runs(out, cases, try std.fmt.parseInt(usize, args[5], 10), args[2..9], setting);
    }
    const pack = try std.Io.Dir.cwd().readFileAlloc(init.io, args[2], init.arena.allocator(), .unlimited);
    var at: usize = 0;
    var index: usize = 0;
    // A record that stops the program is skipped by a second run from the record after it.
    const start = if (args.len > 3) try std.fmt.parseInt(usize, args[3], 10) else 0;
    if (std.mem.eql(u8, args[1], "run")) return runs(out, pack, start, args, null);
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

const marks_len = 1 << 16;

fn number(text: []const u8) !u64 {
    return std.fmt.parseInt(u64, text, 10);
}

fn image(out: *Writer) !void {
    const gpa = std.heap.page_allocator;
    const m = try gpa.create(python.Machine);
    try m.boot(.{ .memory = try gpa.alignedAlloc(u8, .@"8", 64 << 20), .marks = try gpa.alloc(u32, marks_len), .gpa = gpa });
    try m.writeImage(out);
    try out.flush();
}

/// The host of `cases`.
const Setting = struct { volume: []const u8, cwd: []const u8, full: bool };

fn runs(out: *Writer, pack: []const u8, start: usize, args: []const [:0]const u8, setting: ?Setting) !void {
    const gpa = std.heap.page_allocator;
    const memory_len: usize = @intCast(try number(args[4]));
    const fuel = try number(args[5]);
    const slice = try number(args[6]);
    const trace = args.len > 7 and std.mem.eql(u8, args[7], "trace");
    const dump = args.len > 7 and std.mem.eql(u8, args[7], "dump");
    var at: usize = 0;
    var index: usize = 0;
    while (at < pack.len) : (index += 1) {
        const len = std.mem.readInt(u32, pack[at + 1 ..][0..4], .little);
        const source = pack[at + 5 ..][0..len];
        at += 5 + len;
        if (index < start) continue;
        try out.print("# {d}\n", .{index});
        try out.flush();
        const memory = try gpa.alignedAlloc(u8, .@"8", memory_len);
        defer gpa.free(memory);
        const marks = try gpa.alloc(u32, marks_len);
        defer gpa.free(marks);
        const m = try gpa.create(python.Machine);
        defer gpa.destroy(m);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var host: Host = .{ .arena = arena.allocator(), .seed = index + 1 };
        const line = if (setting == null) 0 else std.mem.indexOfScalar(u8, source, '\n').?;
        const name = if (setting == null) "main.py" else source[0..line];
        var options: python.Options = .{ .memory = memory, .marks = marks, .gpa = arena.allocator(), .fuel = fuel };
        if (setting) |s| {
            try host.load(s.volume);
            options.files = host.files(s.full);
            options.host = host.host();
            options.cwd = s.cwd;
            options.argv = &.{name};
        }
        try m.init(options);
        m.start(if (setting == null) source else source[line + 1 ..], name) catch {
            try out.writeAll("no room\n");
            continue;
        };
        const status: python.Result = while (true) {
            const stop = m.run(slice);
            if (trace) try out.print("{d} {d} {x}\n", .{ m.vm.fuel, m.vm.heap.top, hashOf(m) });
            switch (stop) {
                .paused => {},
                .done => |r| break r,
            }
        };
        const limited = if (status.limited) |l| @tagName(l) else "none";
        try out.print("status {d} {s} fuel {d} top {d} ids {d} collections {d} heap {x}\n", .{
            status.status, limited, m.vm.fuel, m.vm.heap.top, m.vm.heap.ids, m.vm.collections, hashOf(m),
        });
        try out.print("stdout {d}\n{s}\nstderr {d}\n{s}\n", .{ m.stdout().len, m.stdout(), m.stderr().len, m.stderr() });
        if (setting != null) {
            var state: std.Io.Writer.Allocating = .init(arena.allocator());
            try host.state(&state.writer);
            try out.print("files {x}\n", .{std.hash.Wyhash.hash(0, state.written())});
        }
        if (dump) try out.writeAll(m.vm.heap.bytes[0..m.vm.heap.top]);
    }
    try out.flush();
}

/// A hash of the heap. It first zeroes the slots above each frame's stack pointer, which a frame
/// leaves as the arena held them and nothing reads.
fn hashOf(m: *python.Machine) u64 {
    const bytes = m.vm.heap.bytes[0..m.vm.heap.top];
    var at: usize = 8;
    while (at < bytes.len) {
        const size = std.mem.readInt(u32, bytes[at + 4 ..][0..4], .little);
        // A frame is kind 18, and its stack pointer is value 5 after the header of 24 bytes.
        if (bytes[at] == 18) {
            const sp: u32 = @intCast(m.vm.heap.field(@intCast(at), 5).asSmall());
            @memset(bytes[at + 24 + 8 * sp .. at + size], 0);
        }
        at += size;
    }
    return std.hash.Wyhash.hash(0, bytes);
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
