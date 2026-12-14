//! Unified diffs for existing files in the private volume. Match both line positions
//! and old bytes exactly. Unlike patch(1), never search for nearby context.
const std = @import("std");
const assert = std.debug.assert;
const max_file = @import("blocks.zig").max_file;
const Bytes = []const u8;
const Invalid = error{InvalidPatch};
const Error = Invalid || error{ NoMatch, Limit, OutOfMemory };
const marker = "\\ No newline at end of file";

/// All slices borrow the immutable patch until apply returns.
pub const Section = struct {
    path: Bytes,
    body: Bytes,
    added: u64,
    removed: u64,

    /// Allocate exactly one file. The caller owns the returned bytes.
    pub fn apply(self: Section, gpa: std.mem.Allocator, original: Bytes) Error![]u8 {
        if (original.len > max_file) return error.Limit;
        if (self.removed > original.len) return error.NoMatch;
        const kept = original.len - self.removed;
        if (self.added > max_file - kept) return error.Limit;
        const result = try gpa.alloc(u8, @intCast(kept + self.added));
        errdefer gpa.free(result);
        var render = Render{ .source = original, .out = result };
        var input = self.body;
        var state: State = .{};
        while (input.len != 0) try state.hunk(&input, &render);
        if (state.new_end and render.source.len != 0) return error.NoMatch;
        try render.write(render.source);
        if (render.out.len != 0) return error.InvalidPatch;
        assert(state.added == self.added);
        assert(state.removed == self.removed);
        return result;
    }
};

/// Consume one whole file, or leave input untouched on a syntax error.
pub fn next(input: *Bytes) Invalid!?Section {
    if (input.len == 0) return null;
    var rest = input.*;
    const path = try header(&rest, "--- a/");
    if (!std.mem.eql(u8, path, try header(&rest, "+++ b/"))) return error.InvalidPatch;
    if (std.mem.findAny(u8, path, "\x00\\\r") != null) return error.InvalidPatch;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, ".."))
            return error.InvalidPatch;
    }
    const body = rest;
    var state: State = .{};
    while (true) {
        state.hunk(&rest, null) catch return error.InvalidPatch;
        if (rest.len == 0 or std.mem.startsWith(u8, rest, "--- a/")) break;
    }
    assert(rest.len < body.len);
    assert(body.len < input.len);
    input.* = rest;
    return .{
        .path = path,
        .body = body[0 .. body.len - rest.len],
        .added = state.added,
        .removed = state.removed,
    };
}

fn header(input: *Bytes, prefix: Bytes) Invalid!Bytes {
    var name = line(input);
    try consume(&name, prefix);
    // A tab separates a filename from diff's optional timestamp.
    return name[0 .. std.mem.findScalar(u8, name, '\t') orelse name.len];
}

fn line(input: *Bytes) Bytes {
    const bytes = input.*;
    const end = std.mem.findScalar(u8, bytes, '\n') orelse bytes.len;
    input.* = bytes[end..];
    if (input.len != 0) input.* = input.*[1..];
    return bytes[0..end];
}

fn consume(input: *Bytes, prefix: Bytes) Invalid!void {
    if (!std.mem.startsWith(u8, input.*, prefix)) return error.InvalidPatch;
    input.* = input.*[prefix.len..];
}

fn number(input: *Bytes) Invalid!u32 {
    if (input.len == 0 or !std.ascii.isDigit(input.*[0])) return error.InvalidPatch;
    var n: u32 = 0;
    while (input.len != 0 and std.ascii.isDigit(input.*[0])) {
        const digit: u32 = input.*[0] - '0';
        if (n > (std.math.maxInt(u32) - digit) / 10) return error.InvalidPatch;
        n = n * 10 + digit;
        input.* = input.*[1..];
    }
    return n;
}

const Range = struct { start: u32, count: u32 };

fn range(input: *Bytes) Invalid!Range {
    const first = try number(input);
    var count: u32 = 1;
    if (input.len != 0 and input.*[0] == ',') {
        input.* = input.*[1..];
        count = try number(input);
    }
    // Empty ranges name the preceding line, nonempty ones the first included line.
    if (count != 0 and first == 0) return error.InvalidPatch;
    const start = first - @as(u32, @intFromBool(count != 0));
    if (count > std.math.maxInt(u32) - start) return error.InvalidPatch;
    return .{ .start = start, .count = count };
}

const State = struct {
    old: u32 = 0,
    new: u32 = 0,
    old_end: bool = false,
    new_end: bool = false,
    added: u64 = 0,
    removed: u64 = 0,

    fn hunk(self: *State, input: *Bytes, render: ?*Render) Error!void {
        var title = line(input);
        try consume(&title, "@@ -");
        const old = try range(&title);
        try consume(&title, " +");
        const new = try range(&title);
        try consume(&title, " @@");
        if (title.len != 0 and title[0] != ' ') return error.InvalidPatch;
        if (old.start < self.old or new.start < self.new) return error.InvalidPatch;
        const gap = old.start - self.old;
        if (new.start - self.new != gap) return error.InvalidPatch;
        if (gap != 0 and (self.old_end or self.new_end)) return error.InvalidPatch;
        if (render) |r| try r.copyLines(gap);
        self.old = old.start + old.count;
        self.new = new.start + new.count;

        var left = old.count;
        var right = new.count;
        var changed = false;
        while (left != 0 or right != 0) {
            const row = line(input);
            if (row.len == 0) return error.InvalidPatch;
            const tag = row[0];
            if (tag != ' ' and tag != '-' and tag != '+') return error.InvalidPatch;
            const end = std.mem.startsWith(u8, input.*, "\\");
            if (end and !std.mem.eql(u8, line(input), marker)) return error.InvalidPatch;
            if (end and row.len == 1) return error.InvalidPatch;
            const text = row[1..];
            const size = text.len + @as(u64, @intFromBool(!end));
            if (tag != '+') {
                if (left == 0 or self.old_end) return error.InvalidPatch;
                left -= 1;
                self.old_end = end;
                if (tag == '-') self.removed += size;
                if (render) |r| try r.match(text, end);
            }
            if (tag != '-') {
                if (right == 0 or self.new_end) return error.InvalidPatch;
                right -= 1;
                self.new_end = end;
                if (tag == '+') self.added += size;
                if (render) |r| {
                    try r.write(text);
                    if (!end) try r.write("\n");
                }
            }
            changed = changed or tag != ' ';
        }
        if (!changed) return error.InvalidPatch;
        assert(left == 0);
        assert(right == 0);
    }
};

const Render = struct {
    source: Bytes,
    out: []u8,

    fn write(self: *Render, bytes: Bytes) Error!void {
        // A stale gap can leave too little space before a later deletion fails to match.
        if (bytes.len > self.out.len) return error.NoMatch;
        @memcpy(self.out[0..bytes.len], bytes);
        self.out = self.out[bytes.len..];
    }

    fn copyLines(self: *Render, count: u32) Error!void {
        const before = self.source;
        for (0..count) |_| {
            const lf = std.mem.findScalar(u8, self.source, '\n') orelse return error.NoMatch;
            self.source = self.source[lf + 1 ..];
        }
        try self.write(before[0 .. before.len - self.source.len]);
    }

    fn match(self: *Render, text: Bytes, end: bool) Error!void {
        if (!std.mem.startsWith(u8, self.source, text)) return error.NoMatch;
        self.source = self.source[text.len..];
        if (end) {
            if (self.source.len != 0) return error.NoMatch;
        } else consume(&self.source, "\n") catch return error.NoMatch;
    }
};

fn fuzzOne(_: void, smith: *std.testing.Smith) anyerror!void { // tidy: vtable
    const testing = std.testing;
    var buf: [4096]u8 = undefined;
    const raw = buf[0..smith.slice(&buf)];
    var input: Bytes = raw;
    while (input.len != 0) {
        const before = input.len;
        const section = (next(&input) catch break) orelse return error.MissingSection;
        try testing.expect(input.len < before);
        const result = section.apply(testing.allocator, "a\nb\nc\n") catch |err| switch (err) {
            error.NoMatch => continue,
            else => return err,
        };
        defer testing.allocator.free(result);
        try testing.expect(result.len <= raw.len + 6);
    }

    // Replace the middle line, then insert after the last. Both gaps must survive.
    const text = raw[0 .. std.mem.findScalar(u8, raw, '\n') orelse raw.len];
    var patch: [4200]u8 = undefined;
    input = try std.fmt.bufPrint(&patch, "--- a/x\n+++ b/x\n@@ -2 +2 @@\n-b\n+{s}\n" ++
        "@@ -3,0 +4 @@\n+z\n", .{text});
    const section = (try next(&input)).?;
    try testing.expectEqualStrings("x", section.path);
    try testing.expectEqual(0, input.len);
    try testing.expectError(error.NoMatch, section.apply(testing.allocator, "a\nx\nc\n"));
    const actual = try section.apply(testing.allocator, "a\nb\nc\n");
    defer testing.allocator.free(actual);
    var expected: [4200]u8 = undefined;
    const want = try std.fmt.bufPrint(&expected, "a\n{s}\nc\nz\n", .{text});
    try testing.expectEqualStrings(want, actual);
}

test "fuzz: unified diff sections preserve unchanged bytes and reject a stale line" {
    // Smith clamps the little-endian slice length to the remaining seed bytes.
    const length = "\xff\xff\xff\xff";
    const header_x = length ++ "--- a/x\n+++ b/x\n";
    const change = header_x ++ "@@ -1,2 +1,2 @@\n a\n-b\n+B\n";
    try std.testing.fuzz({}, fuzzOne, .{ .corpus = &.{
        change ++ "--- a/y\n+++ b/y\n@@ -0,0 +1 @@\n+start\n",
        header_x ++ "@@ -3 +3 @@\n-c\n+C\n" ++ marker ++ "\n",
        header_x ++ "@@ -1 +0,0 @@\n-a\n",
        header_x ++ "@@ -4294967296 +1 @@\n-a\n+A\n",
        header_x ++ "@@ -1 +1 @@\n--- a/x\n+++ b/x\n",
        length ++ "--- a/../x\n+++ b/../x\n@@ -1 +1 @@\n-a\n+b\n",
    } });
}
