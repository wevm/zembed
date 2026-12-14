//! Inspect the entire script before choosing an executor. Run only in the private volume.
const std = @import("std");
const sdk = @import("sdk");
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

pub fn main(init: std.process.Init) !void {
    var os = try sdk.Os.createLite(init.gpa, init.io, .{ .programs = &.{ sdk.fs(), sdk.sh() } });
    defer os.deinit();
    const script: sdk.Os.Shell.Script = .{ .source = "printf A >> log; cargo build" };
    var check = try os.sh.inspect(script);
    defer check.deinit();
    try expect(!check.supported);
    try equal("printf", check.commands[0]);
    try equal("cargo", check.commands[1]);
    try expect(check.missing.len == 1);
    try equal("cargo", check.missing[0]);
    try expect(check.reasons[0].offset == 17);
    try expectError(error.Unsupported, os.sh.exec(script));
    var buf: [32]u8 = undefined;
    try expectError(error.NotFound, os.fs.readFile(.{ .path = "log", .buffer = &buf }));

    var result = try os.sh.exec(.{ .source = "printf A > log; printf B >> log; cat < log | cat" });
    defer result.deinit();
    try equal("AB", result.stdout);
    try equal("", result.stderr);
    try expect(result.exit_code == 0);
    try std.Io.File.stdout().writeStreamingAll(init.io, result.stdout);
    try admission(os);
    try workspace(os);
    try streams(os);
    try simulation(os);
}

fn admission(os: sdk.Os) !void {
    const view = try os.scope(.{ .programs = &.{ "sh", "printf" } });
    var mixed = try view.sh.inspect(.{ .source = "echo A; cargo; cargo" });
    defer mixed.deinit();
    try equal("denied", mixed.reasons[0].code);
    try expect(mixed.missing.len == 1);
    try expectError(error.Denied, view.sh.exec(.{ .source = "echo A; cargo" }));
    try expectError(error.Denied, view.scope(.{ .programs = &.{ "sh", "echo" } }));
    try expectError(error.Denied, view.sh.exec(.{ .source = "printf A > log" }));
    try expectError(error.Denied, os.js.exec(.{ .source = "42" }));
    try expectError(error.Unsupported, os.sh.exec(.{ .source = "/bin/echo hi" }));
    try expectError(error.Denied, os.sh.exec(.{ .source = "cat /etc/hosts" }));
    try expectError(error.Syntax, os.sh.inspect(.{ .source = "echo '" }));
    try expectError(error.Syntax, os.sh.exec(.{ .source = "printf X >> log; echo |" }));
    try expectError(error.Unsupported, os.sh.exec(.{ .source = "printf X >> log; echo *" }));
    for ([_][]const u8{
        "x=y | cat",      "cat | > log", "x=-q; cat \"$x\"", "touch other", "ls log",
        "sort log other", "date",        "shuf",             "git status",  "sleep 1",
        "rm -rf log",     "ls | cat",
    }) |suffix| {
        var source: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&source, "printf X >> log; {s}", .{suffix});
        var report = try os.sh.inspect(.{ .source = text });
        defer report.deinit();
        try expect(!report.supported);
        try expectError(error.Unsupported, os.sh.exec(.{ .source = text }));
    }
    for ([_][]const u8{
        "sh -c 'cargo' \"$(false)\"",
        "bash --norc -lc -- 'cargo; false'",
        "sh -o errexit -ec 'false'",
        "printf \"${x:-${y:+$(false)}}\"",
        "printf \"${x:-'$(false)'}\"",
        "false(){ printf A; }; command -p -- false",
        "false(){ printf A; }; timeout -- 2 false",
        "false(){ printf A; }; sh -c 'false'",
        "printf \"$(false(){ printf x; }; false)$(false)\"",
        "env printf A; cargo",
        "timeout -s TERM 2 false",
        "sort; cargo",
    }) |source| try expectError(error.Denied, view.sh.exec(.{ .source = source }));
    for ([_][]const u8{
        "false(){ printf A; }; printf \"$(false)\"",
        "command -v false",
        "sh(){ printf A; }; sh -lc 'false'",
        "printf ${x:-'$(false)'}",
    }) |source| try expectError(error.Unsupported, view.sh.exec(.{ .source = source }));
    const chain = "command -p env --unset X -C . -- Y=z gtimeout --signal TERM -k 1 2 " ++
        "bash --noprofile -lc -- 'printf é;'\" cargo\"";
    var wrapped = try os.sh.inspect(.{ .source = chain });
    defer wrapped.deinit();
    const names = [_][]const u8{ "command", "env", "gtimeout", "bash", "printf", "cargo" };
    try expect(wrapped.commands.len == names.len);
    for (names, wrapped.commands) |name, found| try equal(name, found);
    const last = wrapped.reasons[wrapped.reasons.len - 1];
    try equal("missing", last.code);
    try expect(last.offset == chain.len - "cargo\"".len);
    var nested = try os.sh.inspect(.{ .source = "echo \"$(cargo build)\"; timeout 5 cargo; sh -c 'git status'; ./run; \"$cmd\"" });
    defer nested.deinit();
    try expect(!nested.supported);
    try expect(nested.missing.len == 2);
    try equal("cargo", nested.missing[0]);
    try equal("git", nested.missing[1]);
    try equal("dynamic", nested.reasons[nested.reasons.len - 1].code);
    const reader = try os.scope(.{ .permissions = .{ .read = &.{"/work"} } });
    try expectError(error.Denied, reader.sh.exec(.{ .source = "printf X | cat >> log" }));
    var buf: [16]u8 = undefined;
    try equal("AB", try os.fs.readFile(.{ .path = "log", .buffer = &buf }));
}

fn workspace(os: sdk.Os) !void {
    const no_files = try os.scope(.{ .programs = &.{ "sh", "sort", "rm", "ls", "cat" } });
    for ([_][]const u8{ "cargo; sort log", "rm -f missing", "ls .", "cat log" }) |source|
        try expectError(error.Denied, no_files.sh.exec(.{ .source = source }));
    const writer = try os.scope(.{ .permissions = .{ .write = &.{"/work"} } });
    try expectError(error.Denied, writer.sh.exec(.{ .source = "ls /work/missing" }));
    const reader = try os.scope(.{ .permissions = .{ .read = &.{"/work"} } });
    try expectError(error.Denied, reader.sh.exec(.{ .source = "rm -f log" }));
    try expectError(error.Unsupported, os.sh.exec(.{ .source = "rm -f log; python -c 'pass'" }));
    try expectError(error.NotFound, os.sh.exec(.{ .source = "printf C >> log; sort missing" }));
    var result = try os.sh.exec(.{
        .source = "sleep 0; printf '31\\n2\\n' > data; ls .; sort -n data | cat; " ++
            "rm -f data; rm -f data; cat log",
    });
    defer result.deinit();
    try equal("data\nlog\n2\n31\nABC", result.stdout);
}

fn streams(os: sdk.Os) !void {
    var sorted = try os.sh.exec(.{ .source = "printf '[31,11]' | jq '.[]' | sort -n | cat" });
    defer sorted.deinit();
    try equal("11\n31\n", sorted.stdout);
    var result = try os.sh.exec(.{ .source = "x='a b'; false && echo bad || printf '%s:%s' \"$x\" \"$?\"; exit 7; echo bad" });
    defer result.deinit();
    try equal("a b:1", result.stdout);
    try expect(result.exit_code == 7);
    var redirected = try os.sh.exec(.{ .source = "printf X > saved | cat; cat saved" });
    defer redirected.deinit();
    try equal("X", redirected.stdout);
    var empty = try os.sh.exec(.{ .source = "env; printf '%s' \"$x\"" });
    defer empty.deinit();
    try equal("", empty.stdout);
}

// Compare a producer with its pipeline on both sides of the kernel's 4096-byte pipe.
fn simulation(os: sdk.Os) !void {
    var source: [9000]u8 = undefined;
    var random = std.Random.DefaultPrng.init(42);
    for (0..32) |seed| {
        const n: u32 = if (seed < 3) @intCast(4095 + seed) else random.random().uintLessThan(u32, 8900);
        const data = source[8..][0..n];
        @memcpy(source[0..8], "printf '");
        for (data) |*c| c.* = 'A' + random.random().uintLessThan(u8, 26);
        const suffix = "' | cat | cat";
        @memcpy(source[8 + n ..][0..suffix.len], suffix);
        var result = try os.sh.exec(.{ .source = source[0 .. 8 + n + suffix.len] });
        defer result.deinit();
        try equal(data, result.stdout);
    }
}
