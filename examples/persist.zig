//! Keep shell and Python edits in a store, and read them from a new owner's JavaScript.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var store = try sdk.stores.memory(init.gpa, init.io);
    defer store.deinit();
    const tools: []const sdk.Runtime.Tool = &.{
        sdk.javascript(.{}), sdk.sh(), sdk.python(), sdk.fs(.{}),
    };
    var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
        .store = &store,
        .tools = tools,
    });
    defer runtime.deinit();
    // Shell and Python write a build number on the stored files.
    var shell = try runtime.sh.exec("printf 120 > build");
    shell.deinit();
    var python = try runtime.py.exec(
        \\n = int(open('build').read())
        \\open('build', 'w').write(str(n + 8))
    , .{});
    python.deinit();

    // Each script committed its edits, so a new owner needs no checkpoint.
    var next = try sdk.Runtime.restore(init.gpa, init.io, .{
        .store = &store,
        .tools = tools,
    });
    defer next.deinit();
    var run = try next.js.exec(
        "text(await tools.fs.readFile('build', 'utf8'))",
        .{},
    );
    defer run.deinit();
    std.debug.print("{s}\n", .{run.output[0].text}); // 128
    try std.testing.expectEqualStrings("128", run.output[0].text);
}
