//! Thaws every committed checkpoint under tests/checkpoints on this build, as
//! specs/core/010-versioning promises. Each subdirectory holds the fixtures one release wrote:
//! `v<spec>` for a spec version, `zcp4` for the format before versioning. A fixture's header
//! decides its outcome: another format, spec version or engine fingerprint must refuse with
//! that reason before anything runs, and any other fixture must resume and finish with the
//! result each scenario states by hand. The current spec version must hold every scenario.
//!
//! check ROOT           checks each fixture.
//! check ROOT --write   writes this build's fixtures to ROOT/v<spec>.
const std = @import("std");
const sdk = @import("sdk");
const assert = std.debug.assert;

const Language = enum { js, sh, py };

/// One wait a release saved: a source that stops at one host call, the reply the resumed run
/// receives, and the result written by hand from the source.
const Scenario = struct {
    name: []const u8,
    language: Language,
    source: []const u8,
    reply: []const u8,
    result: []const u8,
};

const scenarios = [_]Scenario{
    .{
        .name = "js-cell",
        .language = .js,
        .source = "const subtotal = 48\nreturn subtotal + await tools.freight('Lisbon')",
        .reply = "7",
        .result = "55",
    },
    .{
        // The failure branch runs after the restore, and the file it reads predates the wait.
        .name = "shell",
        .language = .sh,
        .source = "echo delayed > status; freight Lisbon || cat status",
        .reply = "{\"status\":1,\"stderr\":\"late\\n\"}",
        .result = "{\"exitCode\":0,\"stderr\":\"late\\n\",\"stdout\":\"delayed\\n\"}",
    },
    .{
        .name = "python",
        .language = .py,
        .source = "print(48 + int(tools.quote(\"Lisbon\")))",
        .reply = "\"7\"",
        .result = "{\"exitCode\":0,\"stderr\":\"\",\"stdout\":\"55\\n\"}",
    },
    .{
        // The checkpoint carries the private volume, which the restoring runtime installs.
        .name = "files",
        .language = .js,
        .source = "await tools.fs.writeFile('order.txt', 'draft')\n" ++
            "const quote = await tools.freight('Lisbon')\n" ++
            "await tools.fs.appendFile('order.txt', ` ${quote}`)\n" ++
            "return await tools.fs.readFile('order.txt', 'utf8')",
        .reply = "7",
        .result = "\"draft 7\"",
    },
};

/// What the header of a fixture requires of this build, by the spec's order of checks.
const Outcome = enum { resumed, format, spec_version, fingerprint };

/// The format version byte this build writes after `ZCP`.
const format = '5';

fn expected(bytes: []const u8) error{NotACheckpoint}!Outcome {
    if (bytes.len < 4 or !std.mem.startsWith(u8, bytes, "ZCP")) return error.NotACheckpoint;
    if (bytes[3] != format) return .format;
    if (bytes.len < 16) return error.NotACheckpoint;
    if (std.mem.readInt(u32, bytes[4..8], .little) != sdk.spec_version) return .spec_version;
    const recorded = std.mem.readInt(u64, bytes[8..16], .little);
    if (recorded != 0 and recorded != sdk.fingerprint) return .fingerprint;
    return .resumed;
}

fn open(gpa: std.mem.Allocator, io: std.Io) !sdk.Runtime {
    // A checkpoint binds the grants it ran under, fuel among them. The v1 fixtures ran at
    // 10 billion units, the default before it fell to 100 million, so the host pins that grant.
    return sdk.Runtime.create(gpa, io, .{
        .tools = &.{ sdk.javascript(.{}), sdk.fs(.{}), sdk.sh(), sdk.python() },
        .limits = .{ .fuel = 10_000_000_000 },
    });
}

fn restore(box: *sdk.Runtime, language: Language, bytes: []const u8) sdk.Error!sdk.Cell {
    return switch (language) {
        .js => box.js.restoreCheckpoint(bytes, &.{}),
        .sh => box.sh.restoreCheckpoint(bytes, &.{}),
        .py => box.py.restoreCheckpoint(bytes, &.{}),
    };
}

/// Restores one fixture and checks it against its header's outcome. Returns that outcome.
fn thaw(gpa: std.mem.Allocator, io: std.Io, scenario: Scenario, bytes: []const u8) !Outcome {
    const outcome = try expected(bytes);
    var box = try open(gpa, io);
    defer box.deinit();
    const restored = restore(&box, scenario.language, bytes);
    if (outcome != .resumed) {
        const got = if (restored) |cell| blk: {
            var resumed = cell;
            resumed.deinit();
            break :blk "a resumed cell";
        } else |err| @errorName(err);
        const want = switch (outcome) {
            .format => "IncompatibleFormat",
            .spec_version => "IncompatibleSpecVersion",
            .fingerprint => "IncompatibleFingerprint",
            .resumed => unreachable,
        };
        if (!std.mem.eql(u8, got, want)) {
            std.debug.print("expected {s}, got {s}\n", .{ want, got });
            return error.WrongRefusal;
        }
        return outcome;
    }
    var cell = try restored;
    defer cell.deinit();
    const wait = (try cell.next()) orelse return error.MissingWait;
    if (wait.pending.len != 1) return error.WrongWait;
    if (wait.events.len != 0) return error.RepeatedEvent;
    try cell.resolve(.{ .id = wait.pending[0].id, .value = scenario.reply });
    if (try cell.next() != null) return error.ExtraWait;
    var result = try cell.result(null);
    defer result.deinit();
    const value = result.value orelse return error.MissingResult;
    if (!std.mem.eql(u8, value, scenario.result)) {
        std.debug.print("resumed to {s}, not {s}\n", .{ value, scenario.result });
        return error.WrongResult;
    }
    return outcome;
}

/// Writes this build's checkpoint of each scenario to `dir`.
fn write(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !void {
    var box = try open(gpa, io);
    defer box.deinit();
    for (scenarios) |scenario| {
        var cell = switch (scenario.language) {
            inline else => |tag| try @field(box, @tagName(tag)).spawn(scenario.source, .{}),
        };
        defer cell.deinit();
        const wait = (try cell.next()) orelse return error.MissingWait;
        assert(wait.pending.len == 1);
        const bytes = try cell.checkpoint();
        defer gpa.free(bytes);
        var name: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&name, "{s}.zcp", .{scenario.name});
        try dir.writeFile(io, .{ .sub_path = path, .data = bytes });
    }
}

fn scenarioOf(file: []const u8) ?Scenario {
    if (!std.mem.endsWith(u8, file, ".zcp")) return null;
    const stem = file[0 .. file.len - ".zcp".len];
    for (scenarios) |scenario| if (std.mem.eql(u8, scenario.name, stem)) return scenario;
    return null;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) return error.Usage;
    const root = try std.Io.Dir.cwd().openDir(io, args[1], .{ .iterate = true });
    var current_name: [16]u8 = undefined;
    const current = try std.fmt.bufPrint(&current_name, "v{d}", .{sdk.spec_version});
    if (args.len == 3 and std.mem.eql(u8, args[2], "--write")) {
        try root.createDirPath(io, current);
        return write(gpa, io, try root.openDir(io, current, .{}));
    }
    return check(gpa, io, arena, root, current);
}

/// Thaws each fixture under `root` in path order, and requires the directory of the current
/// spec version to hold every scenario.
fn check(
    gpa: std.mem.Allocator,
    io: std.Io,
    arena: std.mem.Allocator,
    root: std.Io.Dir,
    current: []const u8,
) !void {
    var paths: std.ArrayList([]const u8) = .empty;
    var walker = try root.walk(arena);
    while (try walker.next(io)) |entry| {
        if (entry.kind == .file and scenarioOf(entry.basename) != null)
            try paths.append(arena, try arena.dupe(u8, entry.path));
    }
    std.mem.sort([]const u8, paths.items, {}, lessThan);
    var counts = std.EnumArray(Outcome, u32).initFill(0);
    var held: [scenarios.len]bool = @splat(false);
    for (paths.items) |path| {
        const scenario = scenarioOf(std.fs.path.basename(path)).?;
        const bytes = try root.readFileAlloc(io, path, arena, .limited(8 << 20));
        const outcome = thaw(gpa, io, scenario, bytes) catch |err| {
            std.debug.print("{s}: {t}\n", .{ path, err });
            return err;
        };
        counts.getPtr(outcome).* += 1;
        if (std.mem.eql(u8, std.fs.path.dirname(path) orelse "", current)) {
            for (scenarios, &held) |s, *slot| {
                if (std.mem.eql(u8, s.name, scenario.name)) slot.* = true;
            }
        }
    }
    for (scenarios, held) |scenario, ok| if (!ok) {
        std.debug.print("{s} lacks {s}.zcp: run zig build checkpoints -Dcheckpoints-write\n", .{
            current, scenario.name,
        });
        return error.MissingFixture;
    };
    std.debug.print("{d} checkpoints: {d} resumed, refused {d} by format, ", .{
        paths.items.len, counts.get(.resumed), counts.get(.format),
    });
    std.debug.print("{d} by spec version, {d} by fingerprint\n", .{
        counts.get(.spec_version), counts.get(.fingerprint),
    });
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}
