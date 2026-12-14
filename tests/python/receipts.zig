//! Drive PY-007 file effects across checkpoints with a host receipt for each intent.
const std = @import("std");
const py = @import("py");
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;

const source =
    \\print('a')
    \\open('log','a').write('ok')
    \\print(open('log').read())
;
const full: py.Policy = .{ .binding = @splat(17), .fuel = 1000, .read = true, .write = true };

const Host = struct {
    body: [py.capacity]u8 = @splat(0),
    len: u32 = 0,

    fn start(self: *Host) !void {
        self.len = py.startFiles(&self.body, source, full) orelse return error.StartFailed;
        try expect(self.len > 0);
        try expect(py.pending(self.body[0..self.len]) == null);
    }

    // Transfer only the live prefix. No old request slice survives the transfer.
    fn moveTo(self: *Host, next: *Host) void {
        std.debug.assert(self != next);
        std.debug.assert(self.len <= py.capacity);
        next.len = self.len;
        @memcpy(next.body[0..self.len], self.body[0..self.len]);
        @memset(&self.body, 0xaa);
        self.len = 0;
    }

    fn nextReceipt(self: *Host, index: u32) !py.Receipt {
        for (0..full.fuel) |_| {
            const body = self.body[0..self.len];
            if (py.pending(body)) |request| {
                try equal("a\n", py.output(body) orelse return error.NoOutput);
                try equal("log", request.path);
                const data: []const u8 = if (index == 1) "ok" else "";
                try equal(data, request.data);
                const kind: @TypeOf(request.kind) = if (index == 2) .read else .append;
                try expect(request.kind == kind);
                // Journal the arguments independently of the checkpoint buffer.
                return .{
                    .binding = full.binding,
                    .request = .{
                        .id = request.id,
                        .kind = request.kind,
                        .path = "log",
                        .data = data,
                    },
                    .reply = .{ .ok = if (index == 2) "old:ok" else "" },
                };
            }
            const step = py.advanceFiles(&self.body, self.len, full, null) orelse
                return error.StepFailed;
            try expect(!step.exited);
            self.len = step.len;
        }
        return error.NoRequest;
    }

    fn settle(self: *Host, receipt: py.Receipt) !void {
        const step = py.advanceFiles(&self.body, self.len, full, receipt) orelse
            return error.ReceiptRejected;
        self.len = step.len;
        try expect(!step.exited);
        try expect(py.pending(self.body[0..self.len]) == null);
    }

    fn reject(self: *Host, receipt: ?py.Receipt) !void {
        const before = self.body;
        try expect(py.advanceFiles(&self.body, self.len, full, receipt) == null);
        try std.testing.expectEqualSlices(u8, &before, &self.body);
    }

    fn stopped(self: *Host) !void {
        const body = self.body[0..self.len];
        try expect(py.pending(body) == null);
        try equal("a\n", py.output(body) orelse return error.NoOutput);
    }
};

fn resumeFiles() !void {
    var host: Host = .{};
    var fresh: Host = .{};
    try host.start();
    var ids: [3]u32 = undefined;
    for (0..3) |i| {
        const receipt = try host.nextReceipt(@intCast(i));
        for (ids[0..i]) |id| try expect(receipt.request.id != id);
        ids[i] = receipt.request.id;
        host.moveTo(&fresh);
        try fresh.settle(receipt);
        fresh.moveTo(&host);
    }
    for (0..full.fuel) |_| {
        const step = py.advanceFiles(&host.body, host.len, full, null) orelse
            return error.StepFailed;
        host.len = step.len;
        const body = host.body[0..host.len];
        try expect(py.pending(body) == null);
        if (step.exited) return equal("a\nold:ok\n", py.output(body) orelse return error.NoOutput);
    }
    return error.NoExit;
}

fn lostAppend() !void {
    var host: Host = .{};
    var fresh: Host = .{};
    try host.start();
    const opened = try host.nextReceipt(0);
    try host.settle(opened);
    var receipt = try host.nextReceipt(1);
    host.moveTo(&fresh);
    try fresh.reject(null);
    try fresh.reject(opened);
    for (0..5) |field| {
        var bad = receipt;
        switch (field) {
            0 => bad.binding[31] ^= 1,
            1 => bad.request.id +%= 1,
            2 => bad.request.kind = .write,
            3 => bad.request.path = "lot",
            4 => bad.request.data = "ox",
            else => unreachable,
        }
        try fresh.reject(bad);
    }

    receipt.reply = .uncertain;
    const step = py.advanceFiles(&fresh.body, fresh.len, full, receipt) orelse
        return error.UncertainRejected;
    try expect(step.exited);
    fresh.len = step.len;
    fresh.moveTo(&host);
    try host.stopped();
    const outcome = py.result(host.body[0..host.len]) orelse return error.NoResult;
    try expect(outcome.code == 1);
    try equal("Uncertain\n", outcome.stderr);
    try host.reject(receipt);
}

fn revokePending(read: bool) !void {
    var host: Host = .{};
    try host.start();
    try host.settle(try host.nextReceipt(0));
    const append = try host.nextReceipt(1);
    if (read) try host.settle(append);
    const receipt = if (read) try host.nextReceipt(2) else append;
    var narrower = full;
    narrower.read = !read;
    narrower.write = read;
    const before = host.body;
    if (py.advanceFiles(&host.body, host.len, narrower, receipt)) |step| {
        try expect(step.exited);
        host.len = step.len;
        try host.stopped();
    } else {
        try std.testing.expectEqualSlices(u8, before[0..host.len], host.body[0..host.len]);
    }
}

fn noRegrant() !void {
    var host: Host = .{};
    var fresh: Host = .{};
    try host.start();
    var narrower = full;
    narrower.write = false;
    const first = py.advanceFiles(&host.body, host.len, narrower, null) orelse
        return error.NarrowingRejected;
    try expect(!first.exited);
    host.len = first.len;
    host.moveTo(&fresh);
    for (0..full.fuel) |_| {
        const step = py.advanceFiles(&fresh.body, fresh.len, full, null) orelse return;
        fresh.len = step.len;
        try expect(py.pending(fresh.body[0..fresh.len]) == null);
        if (step.exited) return fresh.stopped();
    }
    return error.NoExit;
}

pub fn main() !void {
    try resumeFiles();
    try lostAppend();
    try revokePending(false);
    try revokePending(true);
    try noRegrant();
}

test "Python file receipts across host transfers" {
    try main();
}
