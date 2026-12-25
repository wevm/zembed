//! Let a script find the custom action it needs by words, as a model with many tools does.
const std = @import("std");
const sdk = @import("sdk");

const Slack = struct {
    fn users(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        return .{ .value = "[\"ada\"]" };
    }

    fn post(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        return .{ .value = "\"sent\"" };
    }
};

pub fn main(init: std.process.Init) !void {
    var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
        .tools = &.{
            sdk.tool(.{ .name = "slack", .actions = &.{
                .{
                    .name = "list_users",
                    .description = "Lists the workspace's users.",
                    .run = Slack.users,
                },
                .{
                    .name = "post_message",
                    .description = "Posts a message to a channel.",
                    .run = Slack.post,
                },
            } }),
            sdk.search(),
        },
    });
    defer runtime.deinit();

    // The script ranks the actions by its words and reads the best one's path.
    var result = try runtime.js.exec(
        \\const { items } = await search('post a message')
        \\text(items[0].path)
    , .{});
    defer result.deinit();
    std.debug.assert(std.mem.eql(u8, result.output[0].text, "tools.slack.post_message"));
    std.debug.print("{s}\n", .{result.output[0].text});
}
