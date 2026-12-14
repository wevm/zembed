//! In-memory Python operations. The VM checks package selection before binding a module.
//! No module here receives a host handle or submits a request.
const std = @import("std");
const Error = @import("../value.zig").Error;
const Value = @import("../value.zig").Value;

const Module = enum { json, math, @"matplotlib.pyplot", numpy, @"os.path", pandas, posixpath, statistics };

/// This reports compiled support, never permission to import a package.
pub fn has(module: []const u8) bool {
    return std.meta.stringToEnum(Module, module) != null;
}

/// Results borrow the job's inputs and bounded allocator until the VM releases them.
pub fn call(ctx: anytype, module: []const u8, name: []const u8, args: []const Value) Error!Value {
    try ctx.charge(1);
    const id = std.meta.stringToEnum(Module, module) orelse return error.ImportError;
    return switch (id) {
        .json => @import("json.zig").call(ctx, name, args),
        .math, .statistics => @import("math.zig").call(ctx, module, name, args),
        .numpy => @import("numpy.zig").call(ctx, name, args),
        .@"os.path", .posixpath => @import("path.zig").call(ctx, name, args),
        .pandas => @import("pandas.zig").call(ctx, name, args),
        .@"matplotlib.pyplot" => if (std.mem.eql(u8, name, "svg"))
            @import("plot.zig").svg(ctx, args)
        else
            error.AttributeError,
    };
}
