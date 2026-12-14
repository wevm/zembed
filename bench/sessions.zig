//! Code Mode sessions with repeated source, new stored values and nested calls.
//! Drive the stock cell protocol instead of the Rust adapter. Only the child contributes
//! CPU and RSS. Check each report before the next request, including intermediate waits.
const std = @import("std");
const assert = std.debug.assert;
const eql = std.mem.eql;

const tiny = "store('v',6*7)";
const sum = "let s=0; for(let i=1;i<=500000;i++)s+=i; store('v',s)";
const objects =
    \\const a=[]; for(let i=1;i<=10000;i++)a.push({i,label:'item'+i});
    \\let s=0; for(const v of a) s+=v.i+v.label.length; store('v',s)
;
const serial =
    \\let s=0; for(let i=1;i<=128;i++){const v=await tools.t({i});
    \\s+=i*v.i;} store('v',s)
;
const parallel =
    \\const a=[]; for(let i=1;i<=64;i++) a.push(tools.t({i}));
    \\const b=await Promise.all(a);let s=0;
    \\for(let j=0;j<b.length;j++)s+=(j+1)*b[j].i;store('v',s)
;
const counter = "store('v',(load('v') || 0)+1)";
const yielding = "text('before'); yield_control(); text('after'); store('v',42)";

pub const Row = struct {
    name: []const u8,
    source: []const u8,
    cells: u32 = 1,
    // A null result means the counter must equal the one-based cell number.
    expect: ?u64 = null,
    replay: bool = false,
};

// The sums are n(n+1)/2, plus 78,894 label bytes for objects, and n(n+1)(2n+1)/6 for tools.
pub const rows = [_]Row{
    .{ .name = "session-cold", .source = tiny, .expect = 42 },
    .{ .name = "session-warm", .source = tiny, .cells = 100, .expect = 42 },
    .{ .name = "session-numeric", .source = sum, .expect = 125000250000 },
    .{ .name = "session-heap", .source = objects, .expect = 50083894 },
    .{ .name = "session-sequential", .source = serial, .expect = 707264 },
    .{ .name = "session-parallel", .source = parallel, .expect = 89440 },
    .{ .name = "session-yield", .source = yielding, .expect = 42 },
    .{ .name = "session-store", .source = counter, .cells = 100 },
    .{ .name = "session-journal", .source = serial, .cells = 2, .expect = 707264, .replay = true },
    .{ .name = "session-loops", .source = sum, .cells = 20, .expect = 125000250000 },
    .{ .name = "session-objects", .source = objects, .cells = 20, .expect = 50083894 },
    .{ .name = "session-tools", .source = serial, .cells = 20, .expect = 707264 },
    .{ .name = "session-store-long", .source = counter, .cells = 1000 },
};

// Opt in separately from the thirteen rows that CI pairs against the reference build.
pub const soak = [_]Row{
    .{ .name = "soak-counter", .source = counter, .cells = 50000 },
    .{ .name = "soak-objects", .source = objects, .cells = 1000, .expect = 50083894 },
    .{ .name = "soak-tools", .source = serial, .cells = 1000, .expect = 707264 },
};

const Sample = struct { cpu_ms: f64, rss_bytes: f64, wall_ms: f64 };

pub fn run(io: std.Io, argv: []const []const u8, row: Row) !Sample {
    assert(row.cells > 0);
    assert(row.cells <= 50000);
    const start = std.Io.Timestamp.now(io, .awake);
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
        .request_resource_usage_statistics = true,
    });
    defer child.kill(io);
    var input: [8192]u8 = undefined;
    var output: [1024]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &input);
    var writer = child.stdin.?.writerStreaming(io, &output);
    try drive(&reader.interface, &writer.interface, row);
    child.stdin.?.close(io);
    child.stdin = null;
    if (try reader.interface.takeDelimiter('\n') != null) return error.ExtraReply;
    const term = try child.wait(io);
    const wall = std.Io.Timestamp.now(io, .awake).nanoseconds - start.nanoseconds;
    if (term != .exited or term.exited != 0) return error.CellFailed;
    const rss = child.resource_usage_statistics.getMaxRss() orelse return error.MissingPeakRss;
    if (rss == 0) return error.MissingUsage;
    return .{
        .cpu_ms = try cpuMs(child),
        .rss_bytes = @floatFromInt(rss),
        .wall_ms = @as(f64, @floatFromInt(wall)) / 1e6,
    };
}

pub fn drive(in: *std.Io.Reader, out: *std.Io.Writer, row: Row) !void {
    var session = Session{ .in = in, .out = out };
    for (0..row.cells) |i| try session.cell(row, @intCast(i));
}

pub fn cpuMs(child: std.process.Child) !f64 {
    const ru = child.resource_usage_statistics.rusage orelse return error.MissingUsage;
    const us = (ru.utime.sec + ru.stime.sec) * 1000000 + ru.utime.usec + ru.stime.usec;
    if (us <= 0) return error.MissingUsage;
    return @as(f64, @floatFromInt(us)) / 1000;
}

const Session = struct {
    in: *std.Io.Reader,
    out: *std.Io.Writer,
    journal: [128]u32 = undefined,

    fn cell(s: *Session, row: Row, index: u32) !void {
        assert(index < row.cells);
        assert((row.expect == null) == eql(u8, row.source, counter));
        var buf: [192]u8 = undefined;
        // The previous counter reply must store exactly `index` before this start.
        const stored =
            \\{{"stored":[{{"key":"v","value":"{d}"}}],"room":1048576}}
        ;
        const context = if (row.expect == null and index > 0)
            try std.fmt.bufPrint(&buf, stored, .{index})
        else
            "{\"stored\":[],\"room\":1048576}";
        try s.out.print("{{\"id\":\"s\",\"source\":{f},\"context\":{f}}}\n", .{
            std.json.fmt(row.source, .{}), std.json.fmt(context, .{}),
        });
        if (eql(u8, row.source, parallel)) {
            try s.wait(1, 64);
            for (0..64) |k| {
                if (k != 0) try s.wait(1, 0);
                const id: u32 = @intCast(64 - k);
                try s.answer(id, id);
            }
        } else if (eql(u8, row.source, serial)) {
            for (&s.journal, 1..) |*entry, k| {
                const id: u32 = @intCast(k);
                try s.wait(id, 1);
                if (index == 0 or !row.replay) entry.* = id;
                try s.answer(id, entry.*);
            }
        }
        const yielded = eql(u8, row.source, yielding);
        const texts =
            \\[{"text":"before","type":"text"},{"text":"after","type":"text"}]
        ;
        const done = "{{\"status\":1,\"report\":{{\"calls\":[],\"output\":{s}," ++
            "\"stores\":[{{\"key\":\"v\",\"value\":\"{d}\"}}]{s}}}}}";
        try s.check(try std.fmt.bufPrint(&buf, done, .{
            if (yielded) texts else "[]",
            row.expect orelse index + 1,
            if (yielded) ",\"yield\":true" else "",
        }));
    }

    fn wait(s: *Session, first: u32, count: u32) !void {
        assert(first > 0);
        assert(count <= 64);
        var buf: [4096]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        try w.writeAll("{\"status\":0,\"report\":{\"calls\":[");
        for (first..first + count) |id| {
            if (id != first) try w.writeByte(',');
            try w.print(
                \\{{"id":{d},"input":"{{\"i\":{d}}}","tool":"t"}}
            , .{ id, id });
        }
        try w.writeAll("],\"output\":[]}}");
        try s.check(w.buffered());
    }

    fn check(s: *Session, expected: []const u8) !void {
        assert(expected.len > 0);
        assert(expected.len <= 4096);
        try s.out.flush();
        const line = try s.in.takeDelimiter('\n') orelse return error.Closed;
        if (!eql(u8, line, expected)) {
            std.debug.print("expected {s}\nreceived {s}\n", .{ expected, line });
            return error.WrongResult;
        }
    }

    fn answer(s: *Session, id: u32, value: u32) !void {
        assert(id > 0);
        assert(id <= s.journal.len);
        try s.out.print(
            \\{{"id":"s","call":{d},"value":{{"i":{d}}},"failed":false}}
            \\
        , .{ id, value });
    }
};
