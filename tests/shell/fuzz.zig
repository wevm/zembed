//! Inspect hostile source through the private shell and run only admitted scripts.
const std = @import("std");
const shell = @import("shell");
const testing = std.testing;

fn exercise(space: []u8, smith: *testing.Smith) anyerror!void { // tidy: vtable
    var bytes: [65537]u8 = undefined;
    const source = bytes[0..smith.slice(&bytes)];
    const options: shell.Options = .{ .source = source, .memory = 8 << 20, .fuel = 10000000 };
    var fixed = std.heap.FixedBufferAllocator.init(space);
    const gpa = fixed.allocator();
    const invalid = std.mem.findScalar(u8, source, 0) != null or
        !std.unicode.utf8ValidateSlice(source);
    {
        var inspection = shell.run(gpa, options, false) catch |err| {
            if (source.len > 65536) return testing.expectEqual(error.Limit, err);
            if (invalid) return testing.expectEqual(error.InvalidText, err);
            return switch (err) {
                error.Syntax, error.Limit, error.OutOfMemory => {},
                else => err,
            };
        };
        defer inspection.deinit();
        try testing.expect(source.len <= 65536);
        try testing.expect(!invalid);
        try testing.expectEqual(inspection.reasons.len == 0, inspection.supported);
        for (inspection.reasons) |reason| try testing.expect(reason.offset < source.len);
        if (!inspection.supported) return;
        try testing.expectEqual(0, inspection.missing.len);
    }

    // Expansion can change options. File operations have no volume in this host.
    try testing.expectEqual(0, fixed.end_index);
    var execution = shell.run(gpa, options, true) catch |err| return switch (err) {
        error.Denied, error.Unsupported, error.Limit, error.OutOfMemory => {},
        else => err,
    };
    defer execution.deinit();
    try testing.expect(execution.stdout.len <= 65536);
    try testing.expect(execution.stderr.len <= 65536);
}

test "fuzz: shell admission and bounded execution" {
    const space = try testing.allocator.alloc(u8, 8 << 20);
    defer testing.allocator.free(space);
    try testing.fuzz(space, exercise, .{ .corpus = &.{
        "printf '%s\\n' 'a b' | cat | cat",
        "x='a b'; echo $x \"${x}\" \\$x; false || echo $?",
        "echo \\ can\\'t # comment\ntrue && exit 42",
        "printf x >out 2>&1 | cat <in 2>>err",
        "echo $(f(){ true; }; f) $(f)",
        "echo \"${x:-$(echo `sort`)}\" $((1 + $(cat)))",
        "sh -c 'timeout 1 cargo build' $(sort)",
        "if printf A; then printf B",
        "if true; then while false; do echo; done; else :; fi",
        "cat <<EOF\n$cmd\nEOF",
        "printf '%s' \"$(echo |",
        "echo \x00\xff",
        "echo \xf0\x9f\x98",
    } });
}
