//! SH-009. Replace the owner at each checkpoint. Only the private volume, trusted
//! head and receipt survive. Compare each schedule against a hand-computed transcript.
const std = @import("std");
const shell = @import("shell");
const files = @import("files");
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const rejects = std.testing.expectError;
const script = "x=123456789; printf '%s' \"$x\" | cat | cat >> log; false && printf bad; cat log; exit 7";
const request: shell.Slice = .{
    .tenant = "org",
    .workspace = "tree",
    .job = "test-1",
    .options = .{ .source = script, .fuel = 10000, .memory = 8 << 20, .programs = &.{ "sh", "printf", "cat", "false", "exit", "fs" } },
};

const Driver = struct {
    gpa: std.mem.Allocator,
    buffers: [2][]u8,
    trace: std.crypto.hash.sha2.Sha256 = .init(.{}),
    count: u32 = 0,
    peak: u32 = 0,

    fn admission(self: *Driver) !void {
        const a, const b = self.buffers;
        var req = request;
        req.options.source = "printf bad >> log; cargo";
        try rejects(error.Unsupported, shell.advance(self.gpa, req, a));
        req.options.source = "printf bad >> log; python3 -c 'pass'";
        req.options.python = .granted;
        try rejects(error.Unsupported, shell.advance(self.gpa, req, a));
        req.options.python = .absent;
        req.options.programs = &.{"sh"};
        try rejects(error.Denied, shell.advance(self.gpa, req, a));
        req.options.source = "cat file";
        req.options.programs = &.{ "sh", "cat" };
        try rejects(error.Denied, shell.advance(self.gpa, req, a));
        try rejects(error.Limit, shell.advance(self.gpa, request, a[0..32]));
        const step = try shell.advance(self.gpa, request, a);
        try expect(step.intent == null);
        try expect(step.charged == script.len);
        req = request;
        req.previous = step.head;
        req.workspace = "peer";
        try rejects(error.Denied, shell.advance(self.gpa, req, b));
        req.workspace = request.workspace;
        req.options.fuel += 1;
        try rejects(error.Denied, shell.advance(self.gpa, req, b));
        req.options = request.options;
        req.options.access.write = "";
        try rejects(error.Denied, shell.advance(self.gpa, req, b));
        req.options = request.options;
        req.options.programs = &.{ "sh", "printf", "cat", "exit", "fs" };
        try rejects(error.Denied, shell.advance(self.gpa, req, b));
        req.options = request.options;
        req.previous.?.bytes = step.head.bytes[0 .. step.head.bytes.len - 1];
        try rejects(error.InvalidHead, shell.advance(self.gpa, req, b));
        req.previous = step.head;
        a[step.head.bytes.len - 1] ^= 1;
        try rejects(error.InvalidHead, shell.advance(self.gpa, req, b));
    }

    fn operands(self: *Driver) !void {
        var req = request;
        req.options.source = "printf XX | cat a - b | cat";
        req.pipe_bytes = 1;
        req.polls = 1;
        var reads: u32 = 0;
        for (0..64) |i| {
            const step = try shell.advance(self.gpa, req, self.buffers[i % 2]);
            req.previous = step.head;
            req.receipt = null;
            if (step.intent) |intent| {
                reads += 1;
                try equal(if (reads == 1) "a" else "b", intent.file.path);
                const next = self.buffers[(i + 1) % 2];
                req.receipt = .{ .intent = step.head.digest, .slot = intent.slot, .id = reads, .reply = .missing };
                try rejects(error.NotFound, shell.advance(self.gpa, req, next));
                req.receipt.?.reply = .denied;
                try rejects(error.Denied, shell.advance(self.gpa, req, next));
                req.receipt.?.reply = .{ .ok = next[0..65537] };
                try rejects(error.Limit, shell.advance(self.gpa, req, next[65537..]));
                req.receipt.?.reply = .{ .ok = if (reads == 1) "A" else "BB" };
            }
            if (step.result) |result| {
                try expect(reads == 2);
                try equal("AXXBB", result.stdout);
                return;
            }
        }
        return error.Stalled;
    }

    fn run(self: *Driver, width: u32, slice: u32) !u64 {
        var tree = files.Volume.init(self.gpa);
        defer tree.deinit();
        var req = request;
        req.pipe_bytes = width;
        req.polls = slice;
        var id: u32 = 0;
        var charged: u64 = 0;
        for (0..256) |i| {
            const step = try shell.advance(self.gpa, req, self.buffers[i % 2]);
            self.trace.update(&step.head.digest);
            self.count += 1;
            self.peak = @max(self.peak, @as(u32, @intCast(step.head.bytes.len)));
            try expect(step.charged >= charged);
            try expect(step.charged <= req.options.fuel);
            charged = step.charged;
            req.previous = step.head;
            req.receipt = null;
            const next = self.buffers[(i + 1) % 2];
            if (step.intent) |intent| {
                id += 1;
                try expect(intent.file.id == id);
                try equal("log", intent.file.path);
                const reply = try intent.apply(&tree);
                if (intent.file.data.len != 0) {
                    try equal("123456789", intent.file.data);
                    try rejects(error.Uncertain, shell.advance(self.gpa, req, next));
                    _ = try tree.apply(.{}, .{ .op = .append, .path = "log", .a = "B" });
                }
                req.receipt = .{ .intent = step.head.digest, .slot = intent.slot, .id = id, .reply = reply };
                req.receipt.?.id += 1;
                try rejects(error.InvalidHead, shell.advance(self.gpa, req, next));
                req.receipt.?.id = id;
                req.receipt.?.intent[0] ^= 1;
                try rejects(error.InvalidHead, shell.advance(self.gpa, req, next));
                req.receipt.?.intent = step.head.digest;
            }
            if (step.result) |result| {
                try expect(id == 3);
                try expect(result.status == 7);
                try equal("123456789B", result.stdout);
                try equal("", result.stderr);
                const saved = try tree.apply(.{}, .{ .op = .read, .path = "log", .end = 64 });
                try equal(result.stdout, saved.data);
                try rejects(error.InvalidHead, shell.advance(self.gpa, req, next));
                return charged;
            }
        }
        return error.Stalled;
    }
};

fn local() !void {
    var body: [12288]u8 = undefined;
    const sh = shell.local;
    for ([_][]const u8{ "cat /etc/passwd", "printf hi > log", "env", "false", "echo $HOME", "echo ok; env" }) |source| {
        try expect(sh.start(&body, source) == null);
    }
    var text: [4097]u8 = @splat('a');
    @memcpy(text[0..7], "printf ");
    @memcpy(text[4090..4096], " | cat");
    try expect(sh.start(&body, &text) == null);
    for ([_][]const u8{ "printf hi | cat", text[0..4096], "echo OK" }, [_][]const u8{ "hi", text[7..4090], "OK\n" }) |source, expected| {
        var len = sh.start(&body, source) orelse return error.Start;
        try expect(sh.valid(body[0..len], 0, false));
        try expect(sh.advance(body[0..len], len) == null);
        for (1..129) |i| {
            try expect(sh.output(body[0..len]) == null);
            const step = sh.advance(&body, len) orelse return error.Stalled;
            len = step.len;
            const charge: u32 = @intCast(i);
            try expect(!sh.valid(body[0..len], charge - 1, step.exited));
            try expect(!sh.valid(body[0..len], charge, !step.exited));
            body[len - 1] ^= 1;
            try expect(!sh.valid(body[0..len], charge, step.exited));
            body[len - 1] ^= 1;
            try expect(sh.valid(body[0..len], charge, step.exited));
            if (!step.exited) continue;
            try expect(i > 1);
            try equal(expected, sh.output(body[0..len]).?);
            try expect(sh.advance(&body, len) == null);
            std.debug.print("local: {d} source bytes, {d} polls, {d} output bytes\n", .{ source.len, i, expected.len });
            break;
        } else return error.Stalled;
    }
}

// Nano 3bd6e6f9, bin/nanocode-sim/src/workspacestack.rs:621-693. Translate /w to
// /work. Enumerate every one-to-four-line word over the three volume operations.
fn workspace(gpa: std.mem.Allocator) !void {
    const lines = [_][]const u8{
        "printf '%s' 'a\nb' > /work/a.txt\n",
        "printf '%s' c >> /work/a.txt\n",
        "rm -f /work/a.txt\n",
    };
    var runs: u32 = 0;
    for ([_]u32{ 3, 9, 27, 81 }) |bound| {
        for (0..bound) |seed| {
            var tree = files.Volume.init(gpa);
            defer tree.deinit();
            _ = try tree.apply(.{}, .{ .op = .seed, .path = "/work/.keep", .a = "K" });
            _ = try tree.apply(.{}, .{ .op = .seed, .path = "/work/d/e/f", .a = "hidden" });
            _ = try tree.apply(.{}, .{ .op = .seed, .path = "/work/b.txt", .a = "B" });
            var source: [256]u8 = undefined;
            var w = std.Io.Writer.fixed(&source);
            try w.writeAll("ls /work; cat /work/.keep\n");
            var bytes: [16]u8 = undefined;
            var model = std.Io.Writer.fixed(&bytes);
            var present = false;
            var divisor: u32 = 1;
            while (divisor < bound) : (divisor *= 3) {
                const op = (seed / divisor) % 3;
                try w.writeAll(lines[op]);
                if (op != 1) model.end = 0;
                present = op != 2;
                if (present) try model.writeAll(if (op == 0) "a\nb" else "c");
            }
            var options = request.options;
            options.tree = &tree;
            options.programs = &.{ "sh", "fs", "ls", "cat", "printf", "rm" };
            const end = w.end;
            try w.writeAll("cargo build");
            options.source = w.buffered();
            try rejects(error.Unsupported, shell.run(gpa, options, true));
            const read: files.Request = .{ .op = .read, .path = "a.txt", .end = 16 };
            try rejects(error.NotFound, tree.apply(.{}, read));
            options.source = w.buffered()[0..end];
            var result = try shell.run(gpa, options, true);
            defer result.deinit();
            try equal("b.txt\nd\nK", result.stdout);
            try equal("", result.stderr);
            try expect(result.exit_code == 0);
            if (present) try equal(model.buffered(), (try tree.apply(.{}, read)).data) else try rejects(error.NotFound, tree.apply(.{}, read));
            runs += 1;
        }
    }
    std.debug.print("workspace: {d} lists and late cargo rejections\n", .{runs});
}

pub fn main(init: std.process.Init) !void {
    try workspace(init.gpa);
    try local();
    const gpa = init.arena.allocator();
    var driver: Driver = .{
        .gpa = init.gpa,
        .buffers = .{ try gpa.alloc(u8, shell.max_head), try gpa.alloc(u8, shell.max_head) },
    };
    try driver.admission();
    try driver.operands();
    for ([_]u32{ 1, 2, 4, 8, 9, 4096 }) |width| {
        const cost = try driver.run(width, 4096);
        for ([_]u32{ 1, 2, 3, 5, 7 }) |slice| try expect(try driver.run(width, slice) == cost);
    }
    std.debug.print("shell: {d} cuts, max {d} bytes, {x}\n", .{ driver.count, driver.peak, driver.trace.finalResult() });
}
