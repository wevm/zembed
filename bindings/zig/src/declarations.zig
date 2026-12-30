//! The TypeScript declaration that tells a model which tools a script can call. The library
//! writes it from the grants of a runtime, so each call opens one and runs nothing on it.
const std = @import("std");
const core = @import("core.zig");
const zembed = @import("root.zig");
const c = core.c;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Runtime = zembed.Runtime;

pub const Error = error{ OutOfMemory, InvalidSchema };

/// One action of a custom tool.
pub const Action = struct {
    name: []const u8,
    /// The doc comment above the action. Empty text writes none.
    description: []const u8 = "",
    /// The input's JSON Schema as JSON text. Null declares an optional `unknown` input.
    schema: ?[]const u8 = null,
};

/// A custom tool, whose guests call each action as `tools.name.action(input)`.
pub const Tool = struct {
    name: []const u8,
    actions: []const Action,
    /// Guests read each action's value without `await`.
    sync: bool = false,
};

/// What a script reaches.
pub const Grants = struct {
    js: bool = false,
    py: bool = false,
    sh: bool = false,
    fs: bool = false,
    /// The hosts guest `fetch` reaches, or null without `net`.
    net: ?[]const []const u8 = null,
    /// Guests call `search`.
    search: bool = false,
    tools: []const Tool = &.{},
};

/// The declaration of `grants`, in `arena`. `error.InvalidSchema` reports grants that no
/// runtime takes, such as a schema that is not JSON.
pub fn write(arena: Allocator, grants: Grants) Error![]const u8 {
    var tools: std.ArrayList(Runtime.Tool) = .empty;
    if (grants.js) try tools.append(arena, zembed.javascript(.{}));
    if (grants.py) try tools.append(arena, zembed.python());
    if (grants.sh) try tools.append(arena, zembed.sh());
    if (grants.fs) try tools.append(arena, zembed.fs(.{}));
    if (grants.net != null) try tools.append(arena, zembed.network(.{ .send = refuse }));
    if (grants.search) try tools.append(arena, zembed.search());
    for (grants.tools) |tool| {
        const actions = try arena.alloc(Runtime.Action, tool.actions.len);
        for (tool.actions, actions) |from, *to| to.* = .{
            .name = from.name,
            .description = from.description,
            .schema = from.schema,
            .run = unused,
        };
        try tools.append(arena, zembed.tool(.{ .name = tool.name, .actions = actions, .sync = tool.sync }));
    }
    var options: Io.Writer.Allocating = .init(arena);
    Runtime.writeOptions(&options.writer, .{
        .tools = tools.items,
        .permissions = if (grants.net) |net| .{ .net = net } else null,
    }, .{ .lite = true }) catch return error.OutOfMemory;
    var runtime: ?*c.zembed_runtime = null;
    // The runtime runs nothing, so it needs no callbacks.
    try core.check(Error, error.InvalidSchema, c.zembed_runtime_create(core.str(options.written()), null, &runtime));
    defer c.zembed_runtime_release(runtime);
    var out: core.Buffer = .{};
    try core.check(Error, error.OutOfMemory, c.zembed_runtime_declarations(runtime, &out.raw));
    return out.take(arena);
}

fn refuse(_: ?*anyopaque, _: Io, _: Runtime.Network.Hop) Io.Cancelable!Runtime.Network.Reply {
    return .{ .message = "Unsupported" };
}

fn unused(_: ?*anyopaque, _: Io, _: zembed.Invocation) Io.Cancelable!zembed.Answer {
    return .{ .message = "Unsupported" };
}
