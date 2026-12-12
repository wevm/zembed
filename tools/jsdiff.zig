//! Differential runs of Code Mode cells: each case runs on `qjs-cell` (quickjs-ng, the oracle)
//! and on `zembed-cell` (the zembed engine), and every completion line must be equal byte for
//! byte. No normalization applies.
//!
//! A case file holds cells, each after a line `//@ NAME`. Lines before the first case form a
//! header, which goes on the first line of every case in the file. The driver settles each nested call
//! the way a host would, the same way on both sides: a call to `tools.fail` fails with its
//! input, and any other call resolves to its input, so `await tools.echo(x)` is a copy of `x`.
//! A case that is still waiting after 64 rounds fails.
//!
//! A case with `//= LINE` comments runs on the candidate alone, and the texts it prints, one
//! per line, must equal those lines. They record djs's output (`djs run` at the revision in
//! `oracle.lock`) for behavior where quickjs-ng departs from ECMA-262 and djs follows it.
//!
//! With `--fuzz N`, the driver instead runs `N` cells from `jsgen.zig`, seeded from `--seed S`
//! onward, and reduces each that differs to the fewest statements that still differ. With
//! `--trace`, it prints each cell before it runs, so a cell that hangs a side shows last.
//!
//! With `--record-order FILE`, the driver runs the case `surface` on the oracle alone and writes
//! the text it prints to `FILE`: each builtin object's own property names in quickjs-ng's order,
//! which the engine applies to its realm (`src/order.txt`). The same case then checks them.
//!
//! With `--departures FILE`, each line `NAME reason` names a case where the engine departs
//! from quickjs-ng on purpose, as V8's status files list expected outcomes. Such a case must
//! still differ, and the run fails once it matches, so the list cannot go stale.
//!
//! jsdiff ORACLE CANDIDATE (CASE_FILE | CASE_DIR)... [--only NAME] [--max-checks N] [--departures FILE]
//! jsdiff ORACLE CANDIDATE --fuzz N [--seed S]
//! jsdiff ORACLE CANDIDATE CASE_DIR --record-order FILE
const std = @import("std");
const jsgen = @import("jsgen.zig");
const assert = std.debug.assert;

const max_rounds = 64;

const Side = struct {
    child: std.process.Child,
    reader: std.Io.File.Reader,
    writer: std.Io.File.Writer,
    io: std.Io,
    gpa: std.mem.Allocator,
    path: []const u8,
    max_checks: []const u8,

    /// Starts the side again after its process died.
    fn restart(side: *Side) !void {
        side.child.kill(side.io);
        side.* = try open(side.io, side.gpa, side.path, side.max_checks);
    }

    fn open(io: std.Io, gpa: std.mem.Allocator, path: []const u8, max_checks: []const u8) !Side {
        const argv: []const []const u8 = if (max_checks.len > 0)
            &.{ path, "--max-checks", max_checks }
        else
            &.{path};
        var child = try std.process.spawn(io, .{ .argv = argv, .stdin = .pipe, .stdout = .pipe });
        const in_buf = try gpa.alloc(u8, 16 << 20);
        const out_buf = try gpa.alloc(u8, 64 << 10);
        return .{
            .reader = child.stdout.?.readerStreaming(io, in_buf),
            .writer = child.stdin.?.writerStreaming(io, out_buf),
            .child = child,
            .io = io,
            .gpa = gpa,
            .path = path,
            .max_checks = max_checks,
        };
    }

    /// Sends a request that has no reply, such as a drop.
    fn post(side: *Side, line: []const u8) !void {
        assert(std.mem.indexOfScalar(u8, line, '\n') == null);
        try side.writer.interface.writeAll(line);
        try side.writer.interface.writeByte('\n');
        try side.writer.interface.flush();
    }

    /// Sends one request line and returns the completion line, owned by `gpa`.
    fn send(side: *Side, gpa: std.mem.Allocator, line: []const u8) ![]u8 {
        assert(std.mem.indexOfScalar(u8, line, '\n') == null);
        try side.writer.interface.writeAll(line);
        try side.writer.interface.writeByte('\n');
        try side.writer.interface.flush();
        const reply = try side.reader.interface.takeDelimiter('\n') orelse return error.Closed;
        assert(reply.len > 0);
        return gpa.dupe(u8, reply);
    }
};

/// A cell to run. `expect` holds the text of the case's `//= ` lines, joined by newlines,
/// when the case checks the candidate alone against output recorded from djs.
const Case = struct { name: []const u8, source: []const u8, expect: ?[]const u8 = null };

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 4) {
        std.debug.print("usage: jsdiff ORACLE CANDIDATE (CASE_FILE | CASE_DIR)... [--only NAME]\n", .{});
        std.process.exit(2);
    }
    var only: []const u8 = "";
    var max_checks: []const u8 = "";
    var fuzz: u64 = 0;
    var seed: u64 = 1;
    var record: []const u8 = "";
    var departures: []const u8 = "";
    var trace = false;
    var cases: std.ArrayList(Case) = .empty;
    var i: usize = 3;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--only") and i + 1 < args.len) {
            i += 1;
            only = args[i];
            continue;
        }
        if (std.mem.eql(u8, args[i], "--fuzz") and i + 1 < args.len) {
            i += 1;
            fuzz = try std.fmt.parseInt(u64, args[i], 10);
            continue;
        }
        if (std.mem.eql(u8, args[i], "--seed") and i + 1 < args.len) {
            i += 1;
            seed = try std.fmt.parseInt(u64, args[i], 10);
            continue;
        }
        if (std.mem.eql(u8, args[i], "--trace")) {
            trace = true;
            continue;
        }
        if (std.mem.eql(u8, args[i], "--record-order") and i + 1 < args.len) {
            i += 1;
            record = args[i];
            continue;
        }
        if (std.mem.eql(u8, args[i], "--departures") and i + 1 < args.len) {
            i += 1;
            departures = try std.Io.Dir.cwd().readFileAlloc(io, args[i], arena, .limited(1 << 20));
            continue;
        }
        if (std.mem.eql(u8, args[i], "--max-checks") and i + 1 < args.len) {
            i += 1;
            max_checks = args[i];
            continue;
        }
        try load(io, arena, args[i], &cases);
    }
    var oracle = try Side.open(io, arena, args[1], max_checks);
    var candidate = try Side.open(io, arena, args[2], max_checks);
    if (fuzz > 0) return fuzzRun(init.gpa, &oracle, &candidate, seed, fuzz, trace);
    if (record.len > 0) return recordOrder(io, arena, &oracle, cases.items, record);
    var failed: u32 = 0;
    var ran: u32 = 0;
    for (cases.items, 0..) |case, n| {
        if (only.len > 0 and !std.mem.eql(u8, only, case.name)) continue;
        ran += 1;
        const ok = runCase(arena, &oracle, &candidate, case, n) catch |err| blk: {
            // A side that crashed takes the case with it, and a fresh process runs the rest.
            std.debug.print("FAIL {s}: {s}\n", .{ case.name, @errorName(err) });
            try oracle.restart();
            try candidate.restart();
            break :blk false;
        };
        const departs = departure(departures, case.name);
        if (departs) |reason| {
            if (ok) {
                std.debug.print("FAIL {s}: matches quickjs-ng, so drop it from the departures\n", .{case.name});
                failed += 1;
            } else std.debug.print("departs {s}: {s}\n", .{ case.name, reason });
        } else if (!ok) failed += 1;
    }
    std.debug.print("jsdiff: {d} cases, {d} failed\n", .{ ran, failed });
    if (failed > 0) std.process.exit(1);
}

/// The reason `list` gives for `name`, or null when `list` does not name it.
fn departure(list: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, list, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse line.len;
        if (std.mem.eql(u8, line[0..space], name)) return std.mem.trim(u8, line[space..], " ");
    }
    return null;
}

/// Reads the cases of a file, or of each `.js` file in a directory, in name order.
fn load(io: std.Io, arena: std.mem.Allocator, path: []const u8, cases: *std.ArrayList(Case)) !void {
    const cwd = std.Io.Dir.cwd();
    var dir = cwd.openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.NotDir => {
            const text = try cwd.readFileAlloc(io, path, arena, .limited(16 << 20));
            return split(arena, text, cases);
        },
        else => return err,
    };
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".js")) try names.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, lessThan);
    for (names.items) |name| {
        const text = try dir.readFileAlloc(io, name, arena, .limited(16 << 20));
        try split(arena, text, cases);
    }
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Splits a case file at its `//@ NAME` lines.
fn split(arena: std.mem.Allocator, text: []const u8, cases: *std.ArrayList(Case)) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var name: ?[]const u8 = null;
    var header: []const u8 = "";
    var start: usize = 0;
    var at: usize = 0;
    while (lines.next()) |line| {
        const next = at + line.len + 1;
        defer at = next;
        if (!std.mem.startsWith(u8, line, "//@ ")) continue;
        if (name) |n| try cases.append(arena, try caseOf(arena, n, header, text[start..at]));
        if (name == null) header = std.mem.trim(u8, text[0..at], " \r\n");
        name = std.mem.trim(u8, line[4..], " \r");
        start = @min(next, text.len);
    }
    if (name) |n| try cases.append(arena, try caseOf(arena, n, header, text[start..]));
}

/// A case whose first line also holds the file's header, joined into one line. Its `//= `
/// lines, which the cell reads as comments, form its expected output.
fn caseOf(arena: std.mem.Allocator, name: []const u8, header: []const u8, body: []const u8) !Case {
    var expect: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, body, '\n');
    var count: u32 = 0;
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "//= ")) continue;
        if (count > 0) try expect.append(arena, '\n');
        try expect.appendSlice(arena, std.mem.trimEnd(u8, line[4..], "\r"));
        count += 1;
    }
    const expected: ?[]const u8 = if (count > 0) expect.items else null;
    assert((expected == null) == (count == 0));
    assert(expect.items.len <= body.len);
    if (header.len == 0) return .{ .name = name, .source = body, .expect = expected };
    const joined = try arena.dupe(u8, header);
    for (joined) |*ch| if (ch.* == '\n') {
        ch.* = ' ';
    };
    const source = try std.mem.concat(arena, u8, &.{ joined, "; ", body });
    return .{ .name = name, .source = source, .expect = expected };
}

fn runCase(arena: std.mem.Allocator, oracle: *Side, candidate: *Side, case: Case, n: usize) !bool {
    if (case.expect) |expect| return expectCase(arena, candidate, case, expect, n);
    return exchange(arena, oracle, candidate, case, n, true);
}

/// Runs a cell on the candidate alone and compares its output with text recorded from djs,
/// where quickjs-ng departs from ECMA-262. The cell must complete without a tool call.
fn expectCase(
    arena: std.mem.Allocator,
    candidate: *Side,
    case: Case,
    expect: []const u8,
    n: usize,
) !bool {
    assert(case.expect != null);
    var req: std.Io.Writer.Allocating = .init(arena);
    const source = std.json.fmt(case.source, .{});
    try req.writer.print("{{\"id\":\"c{d}\",\"source\":{f}}}", .{ n, source });
    const got = try candidate.send(arena, req.written());
    const text = try outputText(arena, got);
    if (text != null and std.mem.eql(u8, text.?, expect)) return true;
    std.debug.print("FAIL {s} (recorded)\n  want {s}\n  got  {s}\n", .{ case.name, expect, got });
    if (std.mem.startsWith(u8, got, "{\"status\":0")) try candidate.post(try dropLine(arena, n));
    return false;
}

/// The texts a completed reply printed, joined by newlines, or null for a reply that waits.
fn outputText(arena: std.mem.Allocator, reply: []const u8) !?[]const u8 {
    if (std.mem.startsWith(u8, reply, "{\"status\":0")) return null;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, reply, .{});
    const report = parsed.object.get("report") orelse return null;
    const output = report.object.get("output") orelse return null;
    var text: std.ArrayList(u8) = .empty;
    for (output.array.items, 0..) |item, i| {
        if (i > 0) try text.append(arena, '\n');
        const value = item.object.get("text") orelse return null;
        try text.appendSlice(arena, value.string);
    }
    assert(text.items.len >= output.array.items.len -| 1);
    return text.items;
}

/// Runs one cell on both sides, settling each tool call alike, and reports whether every
/// reply matched. With `loud`, a difference prints both replies.
fn exchange(arena: std.mem.Allocator, oracle: *Side, candidate: *Side, case: Case, n: usize, loud: bool) !bool {
    var req: std.Io.Writer.Allocating = .init(arena);
    try req.writer.print("{{\"id\":\"c{d}\",\"source\":{f}}}", .{ n, std.json.fmt(case.source, .{}) });
    var line = req.written();
    var pending: std.ArrayList([]u8) = .empty;
    var round: u32 = 0;
    while (round < max_rounds) : (round += 1) {
        const want = try oracle.send(arena, line);
        const got = try candidate.send(arena, line);
        if (!replyMatches(case.source, want, got)) {
            if (loud) std.debug.print("FAIL {s} (round {d})\n  want {s}\n  got  {s}\n", .{ case.name, round, want, got });
            if (!std.mem.startsWith(u8, want, "{\"status\":0")) {
                if (std.mem.startsWith(u8, got, "{\"status\":0")) try candidate.post(try dropLine(arena, n));
                return false;
            }
            if (std.mem.startsWith(u8, got, "{\"status\":0")) try candidate.post(try dropLine(arena, n));
            try oracle.post(try dropLine(arena, n));
            return false;
        }
        if (!std.mem.startsWith(u8, want, "{\"status\":0")) return true;
        try settleLines(arena, want, n, &pending);
        if (pending.items.len == 0) {
            if (loud) std.debug.print("FAIL {s}: waiting with no call\n", .{case.name});
            try oracle.post(try dropLine(arena, n));
            try candidate.post(try dropLine(arena, n));
            return false;
        }
        line = pending.orderedRemove(0);
    }
    if (loud) std.debug.print("FAIL {s}: still waiting after {d} rounds\n", .{ case.name, max_rounds });
    try oracle.post(try dropLine(arena, n));
    try candidate.post(try dropLine(arena, n));
    return false;
}

/// Writes the text the oracle prints for case `surface` to `path`.
fn recordOrder(io: std.Io, arena: std.mem.Allocator, oracle: *Side, cases: []const Case, path: []const u8) !void {
    const case = for (cases) |c| {
        if (std.mem.eql(u8, c.name, "surface")) break c;
    } else return error.NoSurfaceCase;
    var req: std.Io.Writer.Allocating = .init(arena);
    try req.writer.print("{{\"id\":\"s\",\"source\":{f}}}", .{std.json.fmt(case.source, .{})});
    const reply = try oracle.send(arena, req.written());
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, reply, .{});
    const output = parsed.object.get("report").?.object.get("output").?.array.items;
    assert(output.len == 1);
    const text = output[0].object.get("text").?.string;
    assert(text.len > 0);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = try std.mem.concat(arena, u8, &.{ text, "\n" }) });
}

fn dropLine(arena: std.mem.Allocator, n: usize) ![]u8 {
    return arena.print("{{\"drop\":\"c{d}\"}}", .{n});
}

/// Appends a request that settles each call a waiting completion names.
fn settleLines(arena: std.mem.Allocator, reply: []const u8, n: usize, out: *std.ArrayList([]u8)) !void {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, reply, .{});
    const report = parsed.object.get("report") orelse return;
    const calls = report.object.get("calls") orelse return;
    for (calls.array.items) |item| {
        const call = item.object;
        const id = call.get("id").?.integer;
        const tool = call.get("tool").?.string;
        const input = call.get("input").?.string;
        assert(id > 0);
        const failed = std.mem.eql(u8, tool, "fail");
        try out.append(arena, try arena.print(
            "{{\"id\":\"c{d}\",\"call\":{d},\"value\":{s},\"failed\":{}}}",
            .{ n, id, input, failed },
        ));
    }
}

/// The Math functions where glibc, which quickjs-ng calls, is not correctly rounded and the
/// candidate is: glibc's `cbrt` errs on about half of all inputs, and its IBM `atan`, `asin`,
/// `acos`, and `atan2` on about 1 in 2,000. Matching them bit for bit would copy LGPL code.
const ulp_functions = [_][]const u8{ "Math.cbrt", "Math.atan", "Math.asin", "Math.acos" };

/// Whether two replies match: equal bytes, or, for a cell whose every `Math.` names one of
/// `ulp_functions`, equal bytes apart from numbers that differ by at most 1 ulp. A cell that
/// also calls another Math function compares exactly, so the tolerance hides no other bug.
fn replyMatches(source: []const u8, want: []const u8, got: []const u8) bool {
    if (std.mem.eql(u8, want, got)) return true;
    var at: usize = 0;
    var seen = false;
    while (std.mem.indexOfPos(u8, source, at, "Math.")) |i| : (at = i + 1) {
        const rest = source[i..];
        for (ulp_functions) |f| {
            if (std.mem.startsWith(u8, rest, f)) break;
        } else return false;
        seen = true;
    }
    assert(at <= source.len);
    return seen and withinUlp(want, got);
}

fn isNumberByte(ch: u8) bool {
    return std.ascii.isDigit(ch) or ch == '.' or ch == 'e' or ch == '-' or ch == '+';
}

/// Whether `a` and `b` are equal outside their numbers, and each pair of numbers that differs
/// holds two finite doubles of one sign, adjacent in the order of their bits.
fn withinUlp(a: []const u8, b: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    var guard: usize = 0;
    while (i < a.len and j < b.len and guard <= a.len) : (guard += 1) {
        if (a[i] == b[j] and !std.ascii.isDigit(a[i])) {
            i += 1;
            j += 1;
            continue;
        }
        if (!std.ascii.isDigit(a[i]) and a[i] != '-') return false;
        // A number starts at its first digit, or at a sign only one text has.
        const a_end = numberEnd(a, i);
        const b_end = numberEnd(b, j);
        const x = std.fmt.parseFloat(f64, a[i..a_end]) catch return false;
        const y = std.fmt.parseFloat(f64, b[j..b_end]) catch return false;
        if (!adjacent(x, y)) return false;
        i = a_end;
        j = b_end;
    }
    assert(guard <= a.len + 1);
    return i == a.len and j == b.len;
}

fn numberEnd(s: []const u8, start: usize) usize {
    var end = start;
    while (end < s.len and isNumberByte(s[end])) end += 1;
    assert(end >= start);
    return end;
}

fn adjacent(x: f64, y: f64) bool {
    if (x == y) return true;
    if (!std.math.isFinite(x) or !std.math.isFinite(y)) return false;
    if (std.math.signbit(x) != std.math.signbit(y)) return false;
    const bx: u64 = @bitCast(x);
    const by: u64 = @bitCast(y);
    return @max(bx, by) - @min(bx, by) == 1;
}

/// Runs `count` generated cells from `seed` on and reduces each that differs.
fn fuzzRun(gpa: std.mem.Allocator, oracle: *Side, candidate: *Side, seed: u64, count: u64, trace: bool) !void {
    var failed: u32 = 0;
    var k: u64 = 0;
    while (k < count) : (k += 1) {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var g: jsgen.Gen = .init(arena, seed + k);
        const n = 3 + g.rng.random().uintLessThan(u32, 10);
        var statements = try arena.dupe([]const u8, try g.program(arena, n));
        if (trace) std.debug.print("seed {d}:\n{s}\n", .{ seed + k, try cellSource(arena, statements) });
        if (try sameOn(arena, oracle, candidate, statements)) continue;
        failed += 1;
        statements = try reduce(arena, oracle, candidate, statements);
        const source = try cellSource(arena, statements);
        std.debug.print("FAIL seed {d}:\n{s}\n", .{ seed + k, source });
        _ = runCase(arena, oracle, candidate, .{ .name = "reduced", .source = source }, 0) catch {
            std.debug.print("  the candidate died on the reduced cell\n", .{});
            try candidate.restart();
        };
        if (failed >= 10) break;
    }
    std.debug.print("jsdiff: {d} generated cells from seed {d}, {d} differ\n", .{ k, seed, failed });
    if (failed > 0) std.process.exit(1);
}

fn cellSource(arena: std.mem.Allocator, statements: []const []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll(jsgen.header);
    try out.writer.writeByte('\n');
    for (statements) |st| {
        try out.writer.writeAll(st);
        try out.writer.writeByte('\n');
    }
    try out.writer.writeAll(jsgen.footer);
    return out.written();
}

/// Whether both engines give the same first completion for the cell of `statements`.
fn sameOn(arena: std.mem.Allocator, oracle: *Side, candidate: *Side, statements: []const []const u8) !bool {
    const source = try cellSource(arena, statements);
    return exchange(arena, oracle, candidate, .{ .name = "fuzz", .source = source }, 0, false) catch {
        std.debug.print("  a side died\n", .{});
        try oracle.restart();
        try candidate.restart();
        return false;
    };
}

/// Drops statements one at a time while the cell still differs.
fn reduce(arena: std.mem.Allocator, oracle: *Side, candidate: *Side, start: [][]const u8) ![][]const u8 {
    var statements: std.ArrayList([]const u8) = .fromOwnedSlice(start);
    var i: usize = statements.items.len;
    while (i > 0) {
        i -= 1;
        const dropped = statements.orderedRemove(i);
        if (try sameOn(arena, oracle, candidate, statements.items)) {
            try statements.insert(arena, i, dropped);
        }
    }
    return statements.items;
}
