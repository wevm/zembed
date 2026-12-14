//! Calculate sales revenue and group units sold by product.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .programs = &.{sdk.python()},
    });
    defer os.deinit();

    var result = try os.py().exec(.{
        .packages = &.{ "numpy", "pandas" },
        .source =
        \\import numpy as np
        \\import pandas as pd
        \\
        \\units = [2, 5, 1]
        \\prices = [4, 6, 4]
        \\print(np.dot(units, prices))
        \\
        \\sales = pd.DataFrame({'product': ['tea', 'coffee', 'tea'], 'units': units})
        \\print(sales.groupby('product').sum().to_dict())
        ,
    });
    defer result.deinit();

    try std.Io.File.stdout().writeStreamingAll(init.io, result.stdout);
}
