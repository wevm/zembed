//! Portable driver state before a cell's VM image. Counts and byte lengths are little-endian
//! u32s. The reader borrows all strings and bounds each table by its minimum wire size.
const std = @import("std");
const volume = @import("files");
const Writer = std.Io.Writer;
const Bytes = []const u8;
const Error = error{ InvalidSnapshot, OutOfMemory };

pub fn string(w: *Writer, bytes: Bytes) Writer.Error!void {
    try w.writeInt(u32, @intCast(bytes.len), .little);
    try w.writeAll(bytes);
}

/// The Brain commits one record. No store head moves while the cell edits this workspace.
pub fn workspace(shared: anytype, limit: u32) (Error || error{Limit})![]u8 {
    var data = Writer.Allocating.init(shared.allocator);
    defer data.deinit();
    const identity = shared.machine();
    data.writer.writeAll(&identity) catch return error.OutOfMemory;
    for (0..shared.overlays.items.len + 1) |i| {
        const tree = if (i == 0) &shared.tree.? else &shared.overlays.items[i - 1].overlay.upper;
        var size: u64 = data.written().len;
        for (tree.files.items) |file| size += file.size();
        if (size > limit) return error.Limit;
        volume.storage.Image.pack(tree, &data.writer) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
            else => return error.Limit,
        };
        if (data.written().len > limit) return error.Limit;
    }
    return data.toOwnedSlice();
}

/// Decode every volume before replacing any of them. The fresh runtime owns the mounts,
/// while the saved identity keeps the guest's guarded file observations valid.
pub fn install(shared: anytype, bytes: Bytes) Error!void {
    if (bytes.len < 16) return error.InvalidSnapshot;
    var rest = bytes[16..];
    const trees = try shared.allocator.alloc(volume.Volume, shared.overlays.items.len + 1);
    defer shared.allocator.free(trees);
    for (trees) |*tree| tree.* = .init(shared.allocator);
    defer for (trees) |*tree| tree.deinit();
    for (trees) |*tree| {
        volume.storage.Image.unpack(tree, &rest) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidSnapshot,
        };
    }
    if (rest.len != 0) return error.InvalidSnapshot;
    for (trees[1..], shared.overlays.items) |*tree, item| {
        if (tree.revision < item.initial) return error.InvalidSnapshot;
        if (!volume.overlay.Overlay.validUpper(tree)) return error.InvalidSnapshot;
    }
    shared.identity = bytes[0..16].*;
    const root = &shared.tree.?;
    std.mem.swap(@TypeOf(root.mounts), &root.mounts, &trees[0].mounts);
    std.mem.swap(volume.Volume, root, &trees[0]);
    for (trees[1..], shared.overlays.items) |*tree, item|
        std.mem.swap(volume.Volume, &item.overlay.upper, tree);
}

/// Hash the values and action signatures in declaration order, without any callback addresses.
pub fn bindings(w: *Writer, shared: anytype) Writer.Error!void {
    try w.writeInt(u32, @intCast(shared.env.len), .little);
    for (shared.env) |entry| {
        try string(w, entry.name);
        try string(w, entry.value);
    }
    try w.writeInt(u32, @intCast(shared.custom.len), .little);
    for (shared.custom) |tool| {
        try string(w, tool.name);
        try w.writeByte(@intFromBool(tool.sync));
        try w.writeInt(u32, @intCast(tool.actions.len), .little);
        for (tool.actions) |action| {
            try string(w, action.name);
            try w.writeByte(@intFromBool(action.schema != null));
            if (action.schema) |schema| try string(w, schema);
        }
    }
}

fn writeCall(w: *Writer, call: anytype) Writer.Error!void {
    try w.writeInt(u32, call.id, .little);
    try string(w, call.tool);
    try string(w, call.input);
    try w.writeByte(@intFromBool(call.omitted));
    try w.writeByte(@intFromBool(call.timer_ms != null));
    if (call.timer_ms) |ms| try w.writeInt(u32, ms, .little);
}

/// Write only the live entries. No native pointer, padding or slice capacity crosses hosts.
pub fn write(w: *Writer, saved: anytype, comptime has_scripts: bool) Writer.Error!void {
    try w.writeAll(&saved.binding);
    try string(w, saved.workspace);
    try string(w, saved.run);
    try w.writeInt(u32, saved.parent, .little);
    try w.writeInt(u32, saved.call, .little);
    try w.writeByte(@intFromBool(saved.loan != null));
    if (saved.loan) |fuel| try w.writeInt(u64, fuel, .little);
    try w.writeInt(u32, @intCast(saved.links.len), .little);
    for (saved.links) |link| {
        try w.writeInt(u32, link.local, .little);
        try w.writeInt(u32, link.id, .little);
    }
    try w.writeInt(u32, saved.next_leaf, .little);
    try w.writeByte(@intFromBool(saved.deterministic));
    try w.writeInt(u32, saved.memory, .little);
    try w.writeByte(@backingInt(saved.timers));
    try w.writeInt(u64, saved.settled, .little);
    try w.writeInt(u32, saved.calls, .little);
    try w.writeInt(u64, saved.bytes, .little);
    try w.writeInt(u32, saved.remaining, .little);
    try w.writeInt(u32, @intCast(saved.pending.len), .little);
    for (saved.pending) |id| try w.writeInt(u32, id, .little);
    try w.writeInt(u32, @intCast(saved.output.len), .little);
    for (saved.output) |item| {
        try w.writeByte(@backingInt(item));
        switch (item) {
            .text => |text| try string(w, text),
            .audio => |audio| try string(w, audio.data_url),
            .image => |image| {
                try string(w, image.data_url);
                try string(w, image.detail);
            },
        }
    }
    try w.writeInt(u32, @intCast(saved.logs.len), .little);
    for (saved.logs) |line| {
        try w.writeByte(@backingInt(line.level));
        try string(w, line.text);
    }
    try w.writeInt(u32, @intCast(saved.stored.len), .little);
    for (saved.stored) |entry| {
        try string(w, entry.key);
        try string(w, entry.value);
    }
    try w.writeInt(u32, @intCast(saved.answers.len), .little);
    for (saved.answers) |answer| {
        try writeCall(w, answer.call);
        try string(w, answer.value);
        try w.writeByte(@intFromBool(answer.message != null));
        if (answer.message) |message| try string(w, message);
        try w.writeByte(@intFromBool(answer.now != null));
        if (answer.now) |time| try w.writeInt(u64, @bitCast(time), .little);
        try w.writeByte(@intFromBool(answer.sync));
        try w.writeInt(u32, @intCast(answer.clock.len), .little);
        for (answer.clock) |reading| {
            try w.writeInt(u64, @bitCast(reading.ms), .little);
            try w.writeInt(u32, reading.count, .little);
        }
    }
    try w.writeInt(u32, @intCast(saved.scripts.len), .little);
    if (!has_scripts) return;
    for (saved.scripts) |s| {
        try w.writeByte(@backingInt(s.language));
        try w.writeInt(u32, s.parent orelse 0, .little);
        try string(w, s.input);
        try writeCall(w, s.leaf);
        try w.writeByte(@backingInt(s.kind));
        try w.writeInt(u32, @intCast(s.history.len), .little);
        for (s.history) |effect| {
            try w.writeAll(&effect.key);
            try w.writeByte(@intFromBool(effect.reply.failed));
            try string(w, effect.reply.value);
        }
    }
}

const Reader = struct {
    arena: std.mem.Allocator,
    rest: Bytes,

    fn take(r: *Reader, n: u32) Error!Bytes {
        if (n > r.rest.len) return error.InvalidSnapshot;
        const bytes = r.rest[0..n];
        r.rest = r.rest[n..];
        return bytes;
    }

    fn int(r: *Reader, comptime T: type) Error!T {
        return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }

    fn flag(r: *Reader) Error!bool {
        return switch (try r.int(u8)) {
            0 => false,
            1 => true,
            else => error.InvalidSnapshot,
        };
    }

    fn tag(r: *Reader, comptime T: type) Error!T {
        const value = try r.int(u8);
        if (value >= @typeInfo(T).@"enum".field_names.len) return error.InvalidSnapshot;
        return @fromBackingInt(@intCast(value));
    }

    fn text(r: *Reader) Error!Bytes {
        const bytes = try r.take(try r.int(u32));
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidSnapshot;
        return bytes;
    }

    fn table(r: *Reader, comptime Slice: type, min: u32) Error![]std.meta.Elem(Slice) {
        const n = try r.int(u32);
        if (n > r.rest.len / min) return error.InvalidSnapshot;
        return r.arena.alloc(std.meta.Elem(Slice), n);
    }

    fn call(r: *Reader, comptime T: type) Error!T {
        return .{
            .id = try r.int(u32),
            .tool = try r.text(),
            .input = try r.text(),
            .omitted = try r.flag(),
            .timer_ms = if (try r.flag()) try r.int(u32) else null,
        };
    }

    fn answers(r: *Reader, comptime Slice: type) Error!Slice {
        const result = try r.table(Slice, 25);
        for (result) |*answer| {
            answer.call = try r.call(@TypeOf(answer.call));
            answer.value = try r.text();
            answer.message = if (try r.flag()) try r.text() else null;
            answer.now = if (try r.flag()) @bitCast(try r.int(u64)) else null;
            answer.sync = try r.flag();
            const clock = try r.table(@TypeOf(answer.clock), 12);
            for (clock) |*reading| {
                reading.ms = @bitCast(try r.int(u64));
                reading.count = try r.int(u32);
                if (!std.math.isFinite(reading.ms) or reading.ms < 0 or reading.count == 0)
                    return error.InvalidSnapshot;
            }
            answer.clock = clock;
        }
        return result;
    }

    fn scripts(r: *Reader, comptime Slice: type) Error!Slice {
        const result = try r.table(Slice, 28);
        for (result) |*s| {
            s.language = try r.tag(@TypeOf(s.language));
            const parent = try r.int(u32);
            s.parent = if (parent == 0) null else parent;
            s.input = try r.text();
            s.leaf = try r.call(@TypeOf(s.leaf));
            s.kind = try r.tag(@TypeOf(s.kind));
            const history = try r.table(@TypeOf(s.history), 37);
            for (history) |*effect| {
                effect.key = (try r.take(32))[0..32].*;
                effect.reply.failed = try r.flag();
                effect.reply.value = try r.text();
            }
            s.history = history;
        }
        return result;
    }
};

/// Consume one frame in parent-first order. Slices borrow either the arena or the input.
pub fn read(comptime T: type, arena: std.mem.Allocator, bytes: *Bytes, comptime has_scripts: bool) Error!T {
    var r = Reader{ .arena = arena, .rest = bytes.* };
    var saved: T = undefined;
    saved.binding = (try r.take(32))[0..32].*;
    saved.workspace = try r.take(try r.int(u32));
    saved.run = try r.text();
    saved.parent = try r.int(u32);
    saved.call = try r.int(u32);
    saved.loan = if (try r.flag()) try r.int(u64) else null;
    const links = try r.table(@TypeOf(saved.links), 8);
    for (links) |*link| link.* = .{ .local = try r.int(u32), .id = try r.int(u32) };
    saved.links = links;
    saved.next_leaf = try r.int(u32);
    saved.deterministic = try r.flag();
    saved.memory = try r.int(u32);
    saved.timers = try r.tag(@TypeOf(saved.timers));
    saved.settled = try r.int(u64);
    saved.calls = try r.int(u32);
    saved.bytes = try r.int(u64);
    saved.remaining = try r.int(u32);
    const pending = try r.table(@TypeOf(saved.pending), 4);
    for (pending) |*id| id.* = try r.int(u32);
    saved.pending = pending;
    const output = try r.table(@TypeOf(saved.output), 5);
    for (output) |*item| {
        item.* = switch (try r.tag(std.meta.Tag(@TypeOf(item.*)))) {
            .text => .{ .text = try r.text() },
            .audio => .{ .audio = .{ .data_url = try r.text() } },
            .image => .{ .image = .{ .data_url = try r.text(), .detail = try r.text() } },
        };
    }
    saved.output = output;
    const logs = try r.table(@TypeOf(saved.logs), 5);
    for (logs) |*line| {
        line.level = try r.tag(@TypeOf(line.level));
        line.text = try r.text();
    }
    saved.logs = logs;
    const stored = try r.table(@TypeOf(saved.stored), 8);
    for (stored) |*entry| {
        entry.key = try r.text();
        entry.value = try r.text();
    }
    saved.stored = stored;
    saved.answers = try r.answers(@TypeOf(saved.answers));
    if (has_scripts) {
        saved.scripts = try r.scripts(@TypeOf(saved.scripts));
    } else {
        if (try r.int(u32) != 0) return error.InvalidSnapshot;
        saved.scripts = &.{};
    }
    saved.vm = try r.take(try r.int(u32));
    bytes.* = r.rest;
    return saved;
}
