//! Run the ledger image through the default runtime, which installs the filesystem. The image
//! replaces the module loader on an esnext realm, which has no host binding.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var runtime = try sdk.Runtime.create(init.gpa, init.io, .{});
    defer runtime.deinit();
    var result = try runtime.js.exec("text(ledger.add(7))", .{});
    defer result.deinit();
    std.debug.assert(result.output.len == 1);
    std.debug.assert(result.value == null);
    try std.Io.File.stdout().writeStreamingAll(init.io, result.output[0].text);
}
