//! The part of `curl`'s command line that a host with a network tool answers in the runtime:
//! one GET of one URL. The SDK's host and inspection both decide by `parse`, so any other
//! option goes where an unknown command goes.
const std = @import("std");
const assert = std.debug.assert;
const Bytes = []const u8;

/// The request a command line names.
pub const Curl = struct {
    url: Bytes = "",
    /// The file `-o` names, or null for standard output.
    output: ?Bytes = null,
    fail: bool = false,
    silent: bool = false,
    show_error: bool = false,
};

/// The request, or the first argument the runtime does not support.
pub const Parsed = union(enum) { fetch: Curl, unsupported: Bytes };

const names = std.StaticStringMap(u8).initComptime(.{
    .{ "--fail", 'f' },     .{ "--silent", 's' }, .{ "--show-error", 'S' },
    .{ "--location", 'L' }, .{ "--output", 'o' }, .{ "--url", 'u' },
});

/// Reads `argv`, whose first word is the command. `-L` changes nothing, since the network
/// tool follows redirects and checks each one.
pub fn parse(argv: []const Bytes) Parsed {
    assert(argv.len > 0);
    assert(argv.len <= std.math.maxInt(u32));
    var request: Curl = .{};
    var i: u32 = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (arg.len < 2 or arg[0] != '-') {
            if (arg.len == 0 or request.url.len != 0) return .{ .unsupported = arg };
            request.url = arg;
            continue;
        }
        if (names.get(arg)) |flag| {
            if (flag != 'o' and flag != 'u') {
                const known = set(&request, flag);
                assert(known);
                continue;
            }
            i += 1;
            if (i == argv.len or argv[i].len == 0) return .{ .unsupported = arg };
            if (flag == 'o') {
                request.output = file(argv[i]);
            } else {
                if (request.url.len != 0) return .{ .unsupported = arg };
                request.url = argv[i];
            }
            continue;
        }
        for (arg[1..], 2..) |flag, next| {
            if (flag == 'o') {
                const joined = arg[next..];
                if (joined.len == 0) i += 1;
                if (i == argv.len) return .{ .unsupported = arg };
                request.output = file(if (joined.len == 0) argv[i] else joined);
                break;
            }
            if (!set(&request, flag)) return .{ .unsupported = arg };
        }
    }
    if (request.url.len == 0) return .{ .unsupported = "--url" };
    return .{ .fetch = request };
}

fn file(name: Bytes) ?Bytes {
    return if (std.mem.eql(u8, name, "-")) null else name;
}

fn set(request: *Curl, flag: u8) bool {
    switch (flag) {
        'f' => request.fail = true,
        's' => request.silent = true,
        'S' => request.show_error = true,
        'L' => {},
        else => return false,
    }
    return true;
}
