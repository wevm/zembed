//! The wire JSON of `include/zembed.h`: value types that keep their text, and the writers of the
//! option objects that more than one call takes.
const std = @import("std");
const core = @import("core.zig");
const zembed = @import("root.zig");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// A JSON value kept as its text, borrowed from the parsed bytes.
pub const Raw = struct {
    text: []const u8,

    pub fn jsonParse(_: Allocator, source: anytype, _: std.json.ParseOptions) !Raw {
        const start = source.cursor;
        try source.skipValue();
        var text = std.mem.trim(u8, source.input[start..source.cursor], " \t\r\n:,");
        assert(text.len != 0);
        // A number ends at its delimiter, which the scanner may already have read.
        if (text[0] != '{' and text[0] != '[' and text[0] != '"')
            text = std.mem.trimEnd(u8, text, ",}] \t\r\n");
        return .{ .text = text };
    }
};

/// A JSON object as its entries in order, each value as its text.
pub const Entries = struct {
    items: []const zembed.Stored = &.{},

    pub fn jsonParse(arena: Allocator, source: anytype, options: std.json.ParseOptions) !Entries {
        if (try source.next() != .object_begin) return error.UnexpectedToken;
        var list: std.ArrayList(zembed.Stored) = .empty;
        while (true) {
            const key = switch (try source.nextAllocMax(arena, .alloc_if_needed, options.max_value_len.?)) {
                .string, .allocated_string => |name| name,
                .object_end => break,
                else => return error.UnexpectedToken,
            };
            const value = try Raw.jsonParse(arena, source, options);
            try list.append(arena, .{ .key = key, .value = value.text });
        }
        return .{ .items = list.items };
    }
};

/// Parses a reply of the library, whose slices borrow `text` and `arena`. A reply that does not
/// parse means that the header and the library differ, so it reads as `Unsupported`.
pub fn parse(comptime T: type, arena: Allocator, text: []const u8) error{ OutOfMemory, Unsupported }!T {
    return std.json.parseFromSliceLeaky(T, arena, text, .{
        .allocate = .alloc_if_needed,
        .ignore_unknown_fields = true,
        .max_value_len = std.math.maxInt(u32),
    }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Unsupported,
    };
}

/// Writes one JSON object, a comma before each field but the first.
pub const Object = struct {
    out: *Writer,
    first: bool = true,

    pub fn begin(out: *Writer) Writer.Error!Object {
        try out.writeByte('{');
        return .{ .out = out };
    }

    pub fn end(self: *Object) Writer.Error!void {
        try self.out.writeByte('}');
        self.* = undefined;
    }

    /// Writes the name of a field whose value the caller writes next.
    pub fn name(self: *Object, key: []const u8) Writer.Error!void {
        if (!self.first) try self.out.writeByte(',');
        self.first = false;
        try self.out.print("{f}:", .{std.json.fmt(key, .{})});
    }

    /// Writes a field, or nothing for a null optional.
    pub fn field(self: *Object, key: []const u8, value: anytype) Writer.Error!void {
        if (@typeInfo(@TypeOf(value)) == .optional) {
            if (value) |set| try self.field(key, set);
            return;
        }
        try self.name(key);
        try std.json.Stringify.value(value, .{}, self.out);
    }

    /// Writes a field whose value is JSON text, or nothing for null.
    pub fn raw(self: *Object, key: []const u8, value: ?[]const u8) Writer.Error!void {
        const text = value orelse return;
        try self.name(key);
        try self.out.writeAll(text);
    }
};

/// Refuses text that is not one JSON value, since the options around it carry it verbatim.
pub fn valid(gpa: Allocator, text: []const u8) error{ OutOfMemory, InvalidJson }!void {
    if (!try std.json.validate(gpa, text)) return error.InvalidJson;
}

/// `valid` for a `context`, whose bound the library checks before its text.
pub fn context(gpa: Allocator, text: ?[]const u8) error{ OutOfMemory, InvalidJson, Limit }!void {
    const given = text orelse return;
    if (given.len > core.c.ZEMBED_MAX_CONTEXT_BYTES) return error.Limit;
    return valid(gpa, given);
}

/// Refuses a name given twice, which one JSON object cannot hold.
pub fn distinct(handles: []const zembed.Bytes) error{InvalidJson}!void {
    // The library refuses a longer list for its length.
    if (handles.len > core.c.ZEMBED_MAX_HANDLES) return;
    for (handles, 0..) |handle, i| {
        for (handles[0..i]) |earlier| if (std.mem.eql(u8, earlier.name, handle.name)) return error.InvalidJson;
    }
}

/// Writes a run's or a view's limits.
pub fn scopeLimits(object: *Object, limits: anytype) Writer.Error!void {
    if (limits.fuel == null and limits.memory_bytes == null) return;
    try object.name("limits");
    var fields = try Object.begin(object.out);
    try fields.field("fuel", limits.fuel);
    try fields.field("memoryBytes", limits.memory_bytes);
    try fields.end();
}

/// Writes a cell's limits. The wire holds each in 32 bits, past every ceiling of the library.
pub fn cellLimits(object: *Object, limits: zembed.Limits) Writer.Error!void {
    if (limits.memory_bytes == null and limits.max_checks == null and limits.slice == null) return;
    try object.name("limits");
    var fields = try Object.begin(object.out);
    try fields.field("memoryBytes", clamped(limits.memory_bytes));
    try fields.field("maxChecks", clamped(limits.max_checks));
    try fields.field("slice", clamped(limits.slice));
    try fields.end();
}

fn clamped(value: ?u64) ?u32 {
    return @min(value orelse return null, std.math.maxInt(u32));
}

/// Writes byte handles as base64 strings by name.
pub fn bytes(object: *Object, handles: []const zembed.Bytes) Writer.Error!void {
    if (handles.len == 0) return;
    try object.name("bytes");
    var fields = try Object.begin(object.out);
    for (handles) |handle| {
        try fields.name(handle.name);
        try base64(object.out, handle.data);
    }
    try fields.end();
}

/// Writes `data` as a base64 string.
pub fn base64(out: *Writer, data: []const u8) Writer.Error!void {
    try out.writeByte('"');
    try std.base64.standard.Encoder.encodeWriter(out, data);
    try out.writeByte('"');
}

/// Writes initial `load` values as one object.
pub fn stored(gpa: Allocator, object: *Object, entries: []const zembed.Stored) !void {
    if (entries.len == 0) return;
    try object.name("stored");
    var fields = try Object.begin(object.out);
    for (entries) |entry| {
        if (!std.unicode.utf8ValidateSlice(entry.key)) return error.InvalidJson;
        try valid(gpa, entry.value);
        try fields.raw(entry.key, entry.value);
    }
    try fields.end();
}

/// A timer's call, whose input is its delay in whole milliseconds.
pub fn timer(id: u32, delay: ?Raw) zembed.Call {
    const input = if (delay) |ms| ms.text else "0";
    const ms = std.fmt.parseInt(u32, input, 10) catch unreachable;
    return .{ .id = id, .tool = "setTimeout", .input = input, .timer_ms = ms };
}

/// A call as the library writes it. Every event type shares the one shape.
pub const Item = struct {
    type: enum { tool, timer, @"timer-cleared", message, text, image, audio, store, log, notice, yield },
    id: u32 = 0,
    name: []const u8 = "",
    input: ?Raw = null,
    omitted: bool = false,
    operationId: []const u8 = "",
    delayMs: ?Raw = null,
    data: ?Raw = null,
    text: []const u8 = "",
    dataUrl: []const u8 = "",
    detail: []const u8 = "",
    key: []const u8 = "",
    value: ?Raw = null,
    level: zembed.Log.Level = .log,

    pub fn call(item: Item) zembed.Call {
        assert(item.type == .tool or item.type == .timer);
        if (item.type == .timer) return timer(item.id, item.delayMs);
        return .{
            .id = item.id,
            .tool = item.name,
            .input = if (item.input) |input| input.text else "null",
            .omitted = item.omitted,
            .operation_id = item.operationId,
        };
    }

    pub fn output(item: Item) zembed.Output {
        return switch (item.type) {
            .image => .{ .image = .{ .data_url = item.dataUrl, .detail = item.detail } },
            .audio => .{ .audio = .{ .data_url = item.dataUrl } },
            else => .{ .text = item.text },
        };
    }

    pub fn event(item: Item) zembed.Event {
        return switch (item.type) {
            .tool, .timer => .{ .call = item.call() },
            .text, .image, .audio => .{ .output = item.output() },
            .store => .{ .store = .{ .key = item.key, .value = if (item.value) |v| v.text else "null" } },
            .@"timer-cleared" => .{ .cleared = item.id },
            .message => .{ .message = .{ .name = item.name, .data = if (item.data) |d| d.text else "null" } },
            .log => .{ .log = .{ .level = item.level, .text = item.text } },
            .notice => .{ .notice = item.text },
            .yield => .yield,
        };
    }
};

/// Events in the SDK's form. The slices borrow what `items` borrow.
pub fn events(arena: Allocator, items: []const Item) Allocator.Error![]const zembed.Event {
    const list = try arena.alloc(zembed.Event, items.len);
    for (items, list) |item, *entry| entry.* = item.event();
    return list;
}
