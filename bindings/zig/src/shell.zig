//! What `Shell.inspect` reports of a script, read from the library's JSON.
const std = @import("std");
const json = @import("json.zig");
const Allocator = std.mem.Allocator;

/// What runs a command: a builtin, a function of the script, a utility the shell provides, a
/// registered tool, the host's `sh.command` (or status 127 in `exec`), or a name only
/// running can resolve. `redirection` is a command of redirections and assignments alone.
pub const Kind = enum { builtin, function, utility, tool, unknown, dynamic, redirection };

/// Why a command is `dynamic`: the name comes from an expansion, a function or alias may take
/// its place, a script file, path, directory, earlier file or search decides it, `eval` runs
/// text, the command runs another command, POSIX mode applies, or a substitution fails to parse.
pub const Reason = enum { expansion, function, alias, script, path, directory, files, search, eval, nested, posix, syntax };

/// A path a redirection opens. `allowed` is null when the working directory is unknown.
pub const PathCheck = struct { path: []const u8, write: bool, allowed: ?bool };
/// A URL among a command's static arguments, and whether the network grant allows its host.
pub const UrlCheck = struct { url: []const u8, allowed: bool };

/// One command the script can run, in source order.
pub const Entry = struct {
    line: u32,
    /// Null when the name comes from an expansion.
    name: ?[]const u8,
    /// The arguments after quote removal, or null when any word expands.
    argv: ?[]const []const u8,
    kind: Kind,
    reason: ?Reason = null,
    /// Whether the utility takes its arguments, or null when not a utility with static
    /// arguments, or when the utility runs other commands.
    options: ?bool = null,
    paths: []const PathCheck = &.{},
    urls: []const UrlCheck = &.{},
};

/// Where the script stops parsing, with the token bash names.
pub const Failure = struct { line: u32, token: []const u8 };

pub const Report = struct {
    /// Every command parsed. False when a syntax error ends the script early.
    complete: bool,
    syntax: ?Failure,
    commands: []const Entry,
    /// The library's verdict and JSON, which `runnable` and `write` repeat.
    whole: bool,
    text: []const u8,

    /// Whether the whole script can run here: it parses, no command is dynamic or unknown,
    /// every utility takes its arguments, and the grants allow every path and URL.
    pub fn runnable(r: *const Report) bool {
        return r.whole;
    }

    /// Writes the report as JSON in the SDKs' wire shape.
    pub fn write(r: *const Report, w: *std.Io.Writer) std.Io.Writer.Error!void {
        return w.writeAll(r.text);
    }
};

/// A report and the memory that holds it.
pub const Inspection = struct {
    report: Report,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Inspection) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

const Wire = struct {
    const Path = struct { path: []const u8, access: enum { read, write }, allowed: ?bool };
    const Command = struct {
        line: u32,
        name: ?[]const u8,
        argv: ?[]const []const u8,
        kind: Kind,
        reason: ?Reason,
        options: ?bool,
        paths: []const Path,
        urls: []const UrlCheck,
    };
    complete: bool,
    runnable: bool,
    syntax: ?Failure,
    commands: []const Command,
};

/// Reads the library's report. `text` lives in `arena`.
pub fn read(arena: Allocator, text: []const u8) error{ OutOfMemory, Unsupported }!Report {
    const wire = try json.parse(Wire, arena, text);
    const commands = try arena.alloc(Entry, wire.commands.len);
    for (wire.commands, commands) |from, *to| {
        const paths = try arena.alloc(PathCheck, from.paths.len);
        for (from.paths, paths) |path, *check| check.* = .{
            .path = path.path,
            .write = path.access == .write,
            .allowed = path.allowed,
        };
        to.* = .{
            .line = from.line,
            .name = from.name,
            .argv = from.argv,
            .kind = from.kind,
            .reason = from.reason,
            .options = from.options,
            .paths = paths,
            .urls = from.urls,
        };
    }
    return .{ .complete = wire.complete, .syntax = wire.syntax, .commands = commands, .whole = wire.runnable, .text = text };
}
