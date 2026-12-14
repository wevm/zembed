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

fn borrowed(body: []const u8, field: []const u8) !void {
    try expect(@intFromPtr(field.ptr) >= @intFromPtr(body.ptr));
    try expect(@intFromPtr(field.ptr) + field.len <= @intFromPtr(body.ptr) + body.len);
}

fn accounting(policy: py.Policy) !void {
    var host: Host = .{};
    host.len = py.startFiles(&host.body, source, policy) orelse return error.StartFailed;
    var exited = false;
    var calls: u32 = 0;
    for (0..100) |charge| {
        const body = host.body[0..host.len];
        const view = py.inspectFiles(body) orelse return error.BadImage;
        try borrowed(body, view.source);
        try equal(source, view.source);
        try expect(view.used == charge);
        try expect(view.exited == exited);
        try expect(py.validFiles(body, policy, view.used, exited));
        try expect(py.validFiles(body, policy, view.used + 1, exited));
        try expect(!py.validFiles(body, policy, view.used, !exited));
        if (charge > 0) try expect(!py.validFiles(body, policy, view.used - 1, exited));
        var other = policy;
        other.binding[0] ^= 1;
        try expect(!py.validFiles(body, other, view.used, exited));
        if (exited) {
            try expect(view.request == null);
            const result = py.result(body) orelse return error.NoResult;
            try borrowed(body, result.stdout);
            try borrowed(body, result.stderr);
            try expect(calls == @as(u32, if (policy.write) 3 else 0));
            try equal(if (policy.write) "a\nok\n" else "a\n", result.stdout);
            try equal(if (policy.write) "" else "PermissionError\n", result.stderr);
            return;
        }
        var receipt: ?py.Receipt = null;
        if (view.request) |req| {
            calls += 1;
            try expect(req.id == calls);
            try borrowed(body, req.path);
            try borrowed(body, req.data);
            receipt = .{ .request = req, .binding = policy.binding, .reply = .{ .ok = "" } };
            const oversized: [4097]u8 = @splat('x');
            for ([_][]const u8{ "\xff", &oversized }) |bad| {
                receipt.?.reply = .{ .ok = bad };
                try host.reject(receipt);
            }
            if (req.kind != .read) {
                receipt.?.reply = .{ .ok = "unexpected" };
                try host.reject(receipt);
            }
            receipt.?.reply = .{ .ok = if (req.kind == .read) "ok" else "" };
        }
        const step = py.advanceFiles(&host.body, host.len, policy, receipt) orelse
            return error.AdvanceFailed;
        exited = step.exited;
        host.len = step.len;
    }
    return error.NoExit;
}

fn retained() !void {
    const script = "open('a')\nopen('b')\nprint(open('c').read())";
    var host: Host = .{};
    host.len = py.startFiles(&host.body, script, full) orelse return error.StartFailed;
    const data: [4096]u8 = @splat('z');
    var calls: u32 = 0;
    for (0..40) |_| {
        var receipt: ?py.Receipt = null;
        if (py.pending(host.body[0..host.len])) |req| {
            calls += 1;
            try expect(req.id == calls);
            try expect(host.len < 256);
            receipt = .{ .binding = full.binding, .request = req, .reply = .{ .ok = &data } };
            const before = host.body;
            try expect(py.advanceFiles(host.body[0..host.len], host.len, full, receipt) == null);
            try std.testing.expectEqualSlices(u8, &before, &host.body);
        }
        const step = py.advanceFiles(&host.body, host.len, full, receipt) orelse
            return error.AdvanceFailed;
        host.len = step.len;
        if (step.exited) {
            try expect(calls == 3);
            try equal(&data ++ "\n", py.output(host.body[0..host.len]) orelse return error.NoOutput);
            return;
        }
    }
    return error.NoExit;
}

fn boundaries() !void {
    var host: Host = .{};
    const isolated = py.start(&host.body, "print(42)") orelse return error.StartFailed;
    try expect(py.inspectFiles(host.body[0..isolated]) == null);
    // Load open, load the path, call. Only a host reply needs the fourth reservation.
    for (0..3) |case| {
        var policy = full;
        policy.read = case != 0;
        policy.fuel = if (case == 2) 4 else 3;
        host.len = py.startFiles(&host.body, "open('x')", policy) orelse return error.StartFailed;
        for (0..2) |_| {
            const step = py.advanceFiles(&host.body, host.len, policy, null) orelse
                return error.AdvanceFailed;
            host.len = step.len;
        }
        const before = host.body;
        const call = py.advanceFiles(&host.body, host.len, policy, null);
        if (case == 1) {
            try expect(call == null);
            try std.testing.expectEqualSlices(u8, &before, &host.body);
            continue;
        }
        const step = call orelse return error.AdvanceFailed;
        host.len = step.len;
        const image = host.body[0..host.len];
        try expect(py.validFiles(image, policy, 3, case == 0));
        if (case == 0) continue;
        const request = py.pending(image) orelse return error.NoRequest;
        const terminal = py.advanceFiles(&host.body, host.len, policy, .{
            .binding = policy.binding,
            .request = request,
            .reply = .denied,
        }) orelse return error.ReceiptRejected;
        const failed = host.body[0..terminal.len];
        try expect(py.validFiles(failed, policy, 4, true));
        try expect(!py.validFiles(failed, policy, 3, true));
    }
}

fn reserveRead(over: u32) !void {
    const script = "a=open('a')\nb=open('b')\nc=open('c')";
    // Header and three counted strings cost 86 bytes. Three snapshot lengths add six.
    const middle = py.capacity - 2 * 4096 - 86 - script.len - 6 + over;
    var host: Host = .{};
    host.len = py.startFiles(&host.body, script, full) orelse return error.StartFailed;
    const data: [4096]u8 = @splat('z');
    var calls: u32 = 0;
    for (0..20) |charge| {
        const image = host.body[0..host.len];
        var receipt: ?py.Receipt = null;
        if (py.pending(image)) |req| {
            calls += 1;
            if (calls == 3) try expect(over == 0);
            const reply = if (calls == 2) data[0..middle] else &data;
            receipt = .{ .binding = full.binding, .request = req, .reply = .{ .ok = reply } };
        }
        const before = host.body;
        const step = py.advanceFiles(&host.body, host.len, full, receipt) orelse {
            // Each completed assignment costs four instructions and a settlement.
            try expect(over == 1);
            try expect(charge == 12);
            try expect(calls == 2);
            try std.testing.expectEqualSlices(u8, &before, &host.body);
            return;
        };
        host.len = step.len;
        if (calls == 3) {
            try expect(host.len == py.capacity);
            try expect(py.validFiles(host.body[0..host.len], full, 14, false));
            return;
        }
    }
    return error.Overcommitted;
}

pub fn main() !void {
    try boundaries();
    try reserveRead(0);
    try reserveRead(1);
    try accounting(full);
    var restricted = full;
    restricted.write = false;
    try accounting(restricted);
    try retained();
    try resumeFiles();
    try lostAppend();
    try revokePending(false);
    try revokePending(true);
    try noRegrant();
}

test "Python file receipts across host transfers" {
    try main();
}
