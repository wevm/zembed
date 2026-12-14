//! Check that the Python VM's default JSON encoding reaches a fixed point in one pass.
const std = @import("std");
const vm = @import("python_vm");

const source =
    \\import sys
    \\import json
    \\text = json.dumps(json.loads(sys.argv[1]))
    \\print(text)
    \\print(json.dumps(json.loads(text)))
;

fn fuzzOne(machine: *vm.Machine, smith: *std.testing.Smith) !void {
    // Even an unfinished array cannot cross the VM's 128-container bound.
    var bytes: [128]u8 = undefined;
    const input = bytes[0..smith.slice(&bytes)];
    const fuel = 100_000;
    try machine.init(.{ .argv = &.{ "python3", "-c", source, input }, .fuel = fuel });
    const result = switch (machine.run(fuel)) {
        .done => |result| result,
        else => return error.UnexpectedStop,
    };
    if (result.code != 0) {
        // Only the first parse may reject malformed text or integers outside i64.
        try std.testing.expectEqual(1, result.code);
        try std.testing.expectEqualStrings("", result.stdout);
        if (vm.eq(result.stderr, "OverflowError\n")) return;
        return std.testing.expectEqualStrings("ValueError\n", result.stderr);
    }
    try std.testing.expectEqualStrings("", result.stderr);
    var lines = std.mem.splitScalar(u8, result.stdout, '\n');
    const first = lines.next().?;
    try std.testing.expect(first.len != 0);
    try std.testing.expectEqualStrings(first, lines.next() orelse return error.MissingPass);
    try std.testing.expectEqualStrings("", lines.next() orelse return error.MissingNewline);
    try std.testing.expect(lines.next() == null);
}

// Smith.slice reads a little-endian length before the bytes.
fn seed(comptime text: []const u8) *const [4 + text.len]u8 {
    const bytes = comptime std.mem.toBytes(std.mem.nativeToLittle(u32, text.len)) ++ text.*;
    return &bytes;
}

test "Python JSON normalizes once" {
    const machine = try std.heap.page_allocator.create(vm.Machine);
    defer std.heap.page_allocator.destroy(machine);
    try std.testing.fuzz(machine, fuzzOne, .{ .corpus = &.{
        seed(" [true, false, null, {}, []]\r\n"),
        seed("{\"a\":1,\"b\":{},\"a\":[\"é\",\"\\ud800\\udc00\\udfff\"]}"),
        seed("\"\\u0000\\n\\t\\\\\\\"\""),
        seed("[-9223372036854775808,9223372036854775807]"),
        seed("[-0.0,5e-324,1e308,NaN,Infinity,-Infinity]"),
        seed("9223372036854775808"),
        seed("{\"a\":1,}"),
        seed("[0,]"),
        seed("true false"),
        seed("1e+"),
        seed("\"\\u12"),
        seed("\"\xff\""),
        seed(&@as([128]u8, @splat('['))),
    } });
}

// The Zig fuzz runner needs a build step to drive the instrumented test binary.
pub fn build(b: *std.Build) void {
    const root = b.createModule(.{
        .root_source_file = b.path("json_fuzz.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    const python_vm = b.option([]const u8, "python-vm", "VM root relative to this build file") orelse
        "../../../../src/python/root.zig";
    root.addImport("python_vm", b.createModule(.{
        .root_source_file = b.path(python_vm),
    }));
    const tests = b.addTest(.{ .root_module = root });
    b.default_step.dependOn(&b.addRunArtifact(tests).step);
}
