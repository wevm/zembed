//! Separate package selection from permission to save a plot in the private workspace.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .programs = &.{ sdk.python(), sdk.fs() },
    });
    defer os.deinit();
    const compute = try os.scope(.{ .programs = &.{"py"}, .limits = .{ .fuel = 100000 } });
    const source =
        \\import numpy as np
        \\import pandas as pd
        \\print(np.dot([2, 5], [6, 6]))
        \\data = pd.DataFrame({'k':['b','a','b'], 'v':[2,7,8]})
        \\print(data.groupby('k').sum().to_dict())
    ;
    var result = try compute.py().exec(.{ .source = source, .packages = &.{ "numpy", "pandas" } });
    defer result.deinit();
    try std.testing.expectEqualStrings("42\n{'v': {'a': 7, 'b': 10}}\n", result.stdout);
    try std.testing.expect(result.code == 0);
    try std.testing.expectError(error.Limit, compute.py().exec(.{
        .source = source,
        .fuel = 100001,
    }));
    var absent = try compute.py().exec(.{ .source = source });
    defer absent.deinit();
    try std.testing.expectEqualStrings("ModuleNotFoundError\n", absent.stderr);
    const blocked = [_][]const u8{
        "print(open('secret').read())",
        "import os\nprint(os.path.exists('secret'))",
        "import socket",
        "import subprocess",
    };
    for (blocked) |script| {
        var refusal = try compute.py().exec(.{
            .source = script,
            .packages = &.{ "numpy", "pandas", "matplotlib" },
        });
        defer refusal.deinit();
        try std.testing.expectEqualStrings("PermissionError\n", refusal.stderr);
        try std.testing.expectEqualStrings("", refusal.stdout);
    }

    const plot =
        \\import matplotlib.pyplot as plt
        \\plt.plot([0,1,2], [2,5,3])
        \\plt.savefig('line.svg')
    ;
    var denied = try compute.py().exec(.{ .source = plot, .packages = &.{"matplotlib"} });
    defer denied.deinit();
    try std.testing.expectEqualStrings("PermissionError\n", denied.stderr);
    const writer = try os.scope(.{ .permissions = .{ .write = &.{"/work/line.svg"} } });
    var saved = try writer.py().exec(.{ .source = plot, .packages = &.{"matplotlib"} });
    defer saved.deinit();
    try std.testing.expect(saved.code == 0);
    var buf: [1024]u8 = undefined;
    const svg = try os.fs.readFile(.{ .path = "line.svg", .buffer = &buf });
    try std.testing.expect(std.mem.startsWith(u8, svg, "<svg "));
    try std.Io.File.stdout().writeStreamingAll(init.io, result.stdout);
}
