//! Runs the Code Mode cells of `tests/js` on `zembed-cell` and compares every completion line,
//! byte for byte, with the replies recorded for the case. No normalization applies, except
//! the 1 ulp tolerance of `ulp_functions`.
//!
//! A case file holds cells, each after a line `//@ NAME`. Lines before the first case form a
//! header, which goes on the first line of every case in the file. The driver settles each
//! nested call the way a host would: a call to `tools.fail` fails with its input, and any other
//! call resolves to its input, so `await tools.echo(x)` is a copy of `x`. A case that is still
//! waiting after 64 rounds fails.
//!
//! The file `NAME.out` beside `NAME.js` holds the replies of each case, quickjs-ng's at
//! `a71d444b`, recorded when it was the live oracle and frozen when it left the repository.
//! Each case starts with `//@ NAME HASH`, where `HASH` is the first 16 hex digits of the SHA-256
//! of the case's source, then one reply per line in the order they came. A case with no
//! entry, an entry whose hash differs from its case, and an entry with no case each fail, so a
//! new or edited case needs replies written by hand from ECMA-262 or djs, never from the engine.
//!
//! A case with `//= LINE` comments needs no entry: the texts it prints, one per line, must equal
//! those lines. They record djs's output (`djs run` at the revision in `oracle.lock`).
//!
//! With `--departures FILE`, each line `NAME reason` names a case where the engine departs
//! from its recorded replies on purpose, as V8's status files list expected outcomes. Such a
//! case must still differ, and the run fails once it matches, so the list cannot go stale.
//!
//! jsdiff CANDIDATE (CASE_FILE | CASE_DIR)... [--only NAME] [--max-checks N] [--departures FILE]
const std = @import("std");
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
/// when the case checks its output against text recorded from djs.
const Case = struct { name: []const u8, source: []const u8, expect: ?[]const u8 = null };

/// The replies recorded for one case, from its `.out` file. `used` marks an entry a case read.
const Recorded = struct {
    name: []const u8,
    hash: []const u8,
    replies: []const []const u8,
    used: bool = false,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) {
        std.debug.print("usage: jsdiff CANDIDATE (CASE_FILE | CASE_DIR)... [--only NAME]\n", .{});
        std.process.exit(2);
    }
    var only: []const u8 = "";
    var max_checks: []const u8 = "";
    var departures: []const u8 = "";
    var cases: std.ArrayList(Case) = .empty;
    var recorded: std.ArrayList(Recorded) = .empty;
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--only") and i + 1 < args.len) {
            i += 1;
            only = args[i];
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
        try load(io, arena, args[i], &cases, &recorded);
    }
    var candidate = try Side.open(io, arena, args[1], max_checks);
    var failed: u32 = 0;
    var ran: u32 = 0;
    for (cases.items, 0..) |case, n| {
        const entry = try entryOf(arena, recorded.items, case);
        if (only.len > 0 and !std.mem.eql(u8, only, case.name)) continue;
        ran += 1;
        const ok = runCase(arena, &candidate, case, entry, n) catch |err| blk: {
            // A crash takes the case with it, and a fresh process runs the rest.
            std.debug.print("FAIL {s}: {s}\n", .{ case.name, @errorName(err) });
            try candidate.restart();
            break :blk false;
        };
        const departs = departure(departures, case.name);
        if (departs) |reason| {
            if (ok) {
                const fmt = "FAIL {s}: matches its replies, so drop it from the departures\n";
                std.debug.print(fmt, .{case.name});
                failed += 1;
            } else std.debug.print("departs {s}: {s}\n", .{ case.name, reason });
        } else if (!ok) failed += 1;
    }
    for (recorded.items) |entry| {
        if (entry.used) continue;
        std.debug.print("FAIL {s}: recorded replies with no case of that source\n", .{entry.name});
        failed += 1;
    }
    std.debug.print("jsdiff: {d} cases, {d} failed\n", .{ ran, failed });
    if (failed > 0) std.process.exit(1);
}

/// The recorded entry of `case`, marked used, or null for a case with `//= ` lines or with no
/// entry of the same name and source.
fn entryOf(arena: std.mem.Allocator, recorded: []Recorded, case: Case) !?*const Recorded {
    if (case.expect != null) return null;
    const hash = try hashOf(arena, case.source);
    assert(hash.len == 16);
    for (recorded) |*entry| {
        if (entry.used or !std.mem.eql(u8, entry.name, case.name)) continue;
        if (!std.mem.eql(u8, entry.hash, hash)) continue;
        entry.used = true;
        return entry;
    }
    return null;
}

/// The first 16 hex digits of the SHA-256 of `source`.
fn hashOf(arena: std.mem.Allocator, source: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(source, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..8].*, .lower);
    assert(hex.len == 16);
    return arena.dupe(u8, &hex);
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
fn load(
    io: std.Io,
    arena: std.mem.Allocator,
    path: []const u8,
    cases: *std.ArrayList(Case),
    recorded: *std.ArrayList(Recorded),
) !void {
    const cwd = std.Io.Dir.cwd();
    var dir = cwd.openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.NotDir => {
            const text = try cwd.readFileAlloc(io, path, arena, .limited(16 << 20));
            try split(arena, text, cases);
            assert(std.mem.endsWith(u8, path, ".js"));
            const out = try std.mem.concat(arena, u8, &.{ path[0 .. path.len - 3], ".out" });
            const limit: std.Io.Limit = .limited(64 << 20);
            const replies = cwd.readFileAlloc(io, out, arena, limit) catch |e| switch (e) {
                error.FileNotFound => return,
                else => return e,
            };
            return splitRecorded(arena, replies, recorded);
        },
        else => return err,
    };
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".js"))
            try names.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, lessThan);
    for (names.items) |name| {
        const text = try dir.readFileAlloc(io, name, arena, .limited(16 << 20));
        try split(arena, text, cases);
        const out = try std.mem.concat(arena, u8, &.{ name[0 .. name.len - 3], ".out" });
        const replies = dir.readFileAlloc(io, out, arena, .limited(64 << 20)) catch |e| switch (e) {
            error.FileNotFound => continue,
            else => return e,
        };
        try splitRecorded(arena, replies, recorded);
    }
}

/// Splits an `.out` file at its `//@ NAME HASH` lines. Lines before the first entry starting
/// with `#` are comments.
fn splitRecorded(
    arena: std.mem.Allocator,
    text: []const u8,
    recorded: *std.ArrayList(Recorded),
) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var replies: std.ArrayList([]const u8) = .empty;
    var entry: ?Recorded = null;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "//@ ")) {
            if (entry) |e| try recorded.append(arena, try finish(arena, e, &replies));
            var parts = std.mem.splitScalar(u8, line[4..], ' ');
            const name = parts.first();
            const hash = parts.next() orelse return error.EntryWithoutHash;
            entry = .{ .name = name, .hash = hash, .replies = &.{} };
            continue;
        }
        if (entry == null) {
            if (line[0] != '#') return error.ReplyBeforeEntry;
            continue;
        }
        try replies.append(arena, line);
    }
    if (entry) |e| try recorded.append(arena, try finish(arena, e, &replies));
    assert(replies.items.len == 0);
}

/// `entry` with the replies gathered for it, which leaves `replies` empty.
fn finish(
    arena: std.mem.Allocator,
    entry: Recorded,
    replies: *std.ArrayList([]const u8),
) !Recorded {
    assert(entry.replies.len == 0);
    const owned = try replies.toOwnedSlice(arena);
    assert(replies.items.len == 0);
    return .{ .name = entry.name, .hash = entry.hash, .replies = owned };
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

fn runCase(
    arena: std.mem.Allocator,
    candidate: *Side,
    case: Case,
    entry: ?*const Recorded,
    n: usize,
) !bool {
    if (case.expect) |expect| return expectCase(arena, candidate, case, expect, n);
    const recorded = entry orelse {
        const fmt = "FAIL {s}: no recorded replies for this source in its .out file\n";
        std.debug.print(fmt, .{case.name});
        return false;
    };
    return replay(arena, candidate, case, recorded.replies, n);
}

/// Runs a cell and compares its output with text recorded from djs. The cell must complete
/// without a tool call.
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

/// Runs one cell, settling each tool call as the recorded replies name it, and reports
/// whether every reply matched its recorded one.
fn replay(
    arena: std.mem.Allocator,
    candidate: *Side,
    case: Case,
    replies: []const []const u8,
    n: usize,
) !bool {
    assert(replies.len > 0);
    assert(replies.len <= max_rounds);
    var req: std.Io.Writer.Allocating = .init(arena);
    try req.writer.print(
        "{{\"id\":\"c{d}\",\"source\":{f}}}",
        .{ n, std.json.fmt(case.source, .{}) },
    );
    var line = req.written();
    var pending: std.ArrayList([]u8) = .empty;
    for (replies, 0..) |want, round| {
        const got = withoutValue(try candidate.send(arena, line));
        const waiting = std.mem.startsWith(u8, got, "{\"status\":0");
        if (!replyMatches(case.source, want, got)) {
            const fmt = "FAIL {s} (round {d})\n  want {s}\n  got  {s}\n";
            std.debug.print(fmt, .{ case.name, round, want, got });
            if (waiting) try candidate.post(try dropLine(arena, n));
            return false;
        }
        if (!waiting) return round + 1 == replies.len;
        try settleLines(arena, want, n, &pending);
        if (pending.items.len == 0 or round + 1 == replies.len) {
            std.debug.print("FAIL {s}: waiting after its last recorded reply\n", .{case.name});
            try candidate.post(try dropLine(arena, n));
            return false;
        }
        line = pending.orderedRemove(0);
    }
    unreachable;
}

fn dropLine(arena: std.mem.Allocator, n: usize) ![]u8 {
    return arena.print("{{\"drop\":\"c{d}\"}}", .{n});
}

/// Appends a request that settles each call a waiting completion names.
fn settleLines(
    arena: std.mem.Allocator,
    reply: []const u8,
    n: usize,
    out: *std.ArrayList([]u8),
) !void {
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

/// The Math functions where glibc, which the recorded replies came through, is not correctly
/// rounded and the candidate is: glibc's `cbrt` errs on about half of all inputs, and its IBM
/// `atan`, `asin`, `acos`, and `atan2` on about 1 in 2,000. Matching them bit for bit would copy
/// LGPL code.
const ulp_functions = [_][]const u8{ "Math.cbrt", "Math.atan", "Math.asin", "Math.acos" };

/// The reply without the report's `value`, which the replies recorded from quickjs-ng predate.
/// A finished cell reports its value as the report's last key, one JSON string, so the reply
/// ends `"}}` after it. A store entry's `value` never ends the reply. The SDK suites check
/// values against expectations written by hand.
fn withoutValue(reply: []u8) []u8 {
    const key = ",\"value\":\"";
    const start = std.mem.lastIndexOf(u8, reply, key) orelse return reply;
    var i = start + key.len;
    while (i < reply.len and reply[i] != '"') : (i += 1) {
        if (reply[i] == '\\') i += 1;
    }
    if (i >= reply.len or !std.mem.eql(u8, reply[i + 1 ..], "}}")) return reply;
    reply[start] = '}';
    reply[start + 1] = '}';
    assert(start + 2 <= reply.len);
    return reply[0 .. start + 2];
}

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
