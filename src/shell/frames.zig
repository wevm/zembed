//! SH-009. Encode live spans of one kernel pipeline between polls. Rebuild topology
//! from the admitted stages, never from pointers or endpoint indices in a checkpoint.
const std = @import("std");
const kernel = @import("kernel");
const pipe = @import("pipeline.zig");
const Bytes = []const u8;
const Frame = std.meta.Elem(@FieldType(kernel.Image, "processes"));
const Error = error{ InvalidHead, Limit };

pub const Encoder = struct {
    w: std.Io.Writer,

    pub fn number(self: *Encoder, n: u32) Error!void {
        self.w.writeInt(u32, n, .little) catch return error.Limit;
    }

    pub fn wide(self: *Encoder, n: u64) Error!void {
        self.w.writeInt(u64, n, .little) catch return error.Limit;
    }

    pub fn span(self: *Encoder, bytes: Bytes) Error!Bytes {
        try self.number(@intCast(bytes.len));
        const start = self.w.end;
        self.w.writeAll(bytes) catch return error.Limit;
        return self.w.buffered()[start..];
    }

    fn process(self: *Encoder, p: *const Frame, stage: *const pipe.Process) Error!void {
        try self.number(@backingInt(p.phase));
        if (p.phase == .done) return;
        try self.number(p.count);
        try self.number(@intFromBool(p.broken));
        try self.number(@intFromBool(p.eof));
        if (p.phase == .ready) {
            _ = try self.span(if (stage.result == null) p.input.bytes[0..p.input.len] else "");
            try self.number(@intFromBool(p.response != null));
        }
        if (p.phase == .writing or p.response != null)
            _ = try self.span(p.pending_bytes.bytes[0..p.pending_bytes.len]);
        try self.number(stage.next);
        try self.number(@intFromBool(stage.result != null));
        if (stage.result) |result| {
            try self.number(result.status);
            try self.number(@intFromBool(stage.writing));
            try self.number(@intFromBool(stage.diagnostic));
            _ = try self.span(result.stdout);
            _ = try self.span(result.stderr);
        } else {
            try self.number(stage.operand);
            try self.number(@intFromBool(stage.input != null));
            _ = try self.span(stage.input orelse p.state[0..stage.used]);
            try self.number(stage.count);
            for (stage.entries[0..stage.count]) |entry| _ = try self.span(entry.value);
        }
    }

    pub fn save(self: *Encoder, im: *const kernel.Image, host: *const pipe.Host) Error!void {
        try self.wide(im.fuel);
        try self.wide(im.transferred);
        try self.number(im.cursor);
        try self.number(im.processes[0].code);
        _ = try self.span(im.stdout.bytes[0..im.stdout.len]);
        _ = try self.span(im.stderr.bytes[0..im.stderr.len]);
        for (host.processes, 1..) |*stage, slot| {
            try self.process(&im.processes[slot], stage);
            if (slot == host.processes.len) break;
            const edge = &im.pipes[slot];
            const n = @min(edge.capacity - edge.head, edge.len);
            try self.number(edge.len);
            self.w.writeAll(edge.storage[edge.head..][0..n]) catch return error.Limit;
            self.w.writeAll(edge.storage[0 .. edge.len - n]) catch return error.Limit;
        }
    }
};

pub const Decoder = struct {
    r: std.Io.Reader,

    pub fn number(self: *Decoder, max: u32) Error!u32 {
        const n = self.r.takeInt(u32, .little) catch return error.InvalidHead;
        if (n > max) return error.InvalidHead;
        return n;
    }

    pub fn wide(self: *Decoder, max: u64) Error!u64 {
        const n = self.r.takeInt(u64, .little) catch return error.InvalidHead;
        if (n > max) return error.InvalidHead;
        return n;
    }

    pub fn span(self: *Decoder, max: u32) Error!Bytes {
        const n = try self.number(max);
        return self.r.take(n) catch error.InvalidHead;
    }

    fn copy(self: *Decoder, dest: []u8) Error!u32 {
        const data = try self.span(@intCast(dest.len));
        @memcpy(dest[0..data.len], data);
        return @intCast(data.len);
    }

    fn process(self: *Decoder, p: *Frame, stage: *pipe.Process) Error!void {
        const Phase = @FieldType(Frame, "phase");
        p.phase = std.enums.fromInt(Phase, try self.number(255)) orelse return error.InvalidHead;
        switch (p.phase) {
            .done => return,
            .reading, .writing, .ready, .file => {},
            else => return error.InvalidHead,
        }
        p.count = try self.number(65536);
        p.broken = try self.number(1) == 1;
        p.eof = try self.number(1) == 1;
        if (p.phase == .ready) {
            p.input.len = try self.copy(&p.input.bytes);
            if (try self.number(1) == 1) p.response = .ok;
        }
        if (p.phase == .writing or p.response != null)
            p.pending_bytes.len = try self.copy(&p.pending_bytes.bytes);
        stage.next = try self.number(@intCast(stage.stage.redirects.len));
        for (stage.stage.redirects[0..stage.next]) |r| _ = stage.redirect(r, 0);
        if (try self.number(1) == 1) {
            // A simple redirect clears its stdout before it waits for publication.
            stage.publish = null;
            const status: u8 = @intCast(try self.number(255));
            stage.writing = try self.number(1) == 1;
            stage.diagnostic = try self.number(1) == 1;
            const out = try self.span(65536);
            const err = try self.span(65536);
            const pending = if (stage.diagnostic) err else out;
            if (stage.writing and p.phase == .ready and p.count > pending.len) return error.InvalidHead;
            if (stage.diagnostic and out.len != 0) return error.InvalidHead;
            stage.result = .{ .status = status, .stdout = out, .stderr = err };
            return;
        }
        stage.operand = try self.number(@intCast(stage.stage.args.len));
        const complete = try self.number(1) == 1;
        stage.used = try self.copy(&p.state);
        if (complete) stage.input = p.state[0..stage.used];
        stage.count = try self.number(@min(stage.operand, stage.entries.len));
        var index: u32 = 0;
        for (stage.entries[0..stage.count]) |*entry| {
            while (index < stage.operand and std.mem.eql(u8, stage.stage.args[index], "-")) index += 1;
            if (index == stage.operand) return error.InvalidHead;
            const start = stage.used;
            stage.used += try self.copy(p.state[start..]);
            entry.* = .{ .name = stage.stage.args[index], .value = p.state[start..stage.used] };
            index += 1;
        }
    }

    pub fn load(self: *Decoder, im: *kernel.Image, host: *pipe.Host) Error!void {
        im.fuel = try self.wide(im.limits.fuel);
        im.transferred = try self.wide(im.limits.io_bytes);
        im.cursor = try self.number(15);
        im.processes[0].code = @intCast(try self.number(255));
        im.stdout.len = try self.copy(&im.stdout.bytes);
        im.stderr.len = try self.copy(&im.stderr.bytes);
        for (host.processes, 1..) |*stage, slot| {
            const p = &im.processes[slot];
            try self.process(p, stage);
            if (slot > 1) im.pipes[slot - 1].reader_closed = p.phase == .done;
            if (slot == host.processes.len) break;
            const edge = &im.pipes[slot];
            edge.writer_closed = p.phase == .done;
            edge.len = try self.copy(edge.storage[0..edge.capacity]);
        }
    }
};
