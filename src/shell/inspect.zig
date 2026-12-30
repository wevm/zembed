//! Static inspection of a script before it runs: each command it can run, what runs it, whether
//! the utility takes its arguments, and whether the grants allow its redirections. A host
//! reads the report to choose between running a whole script here and sending it elsewhere,
//! so a script never starts here and then runs again on another machine.
//!
//! Inspection parses with the parser that runs the script (`syntax.zig`) and finds the
//! substitutions that the interpreter runs (`interp.substitutionTexts`). It resolves each
//! static command name with `Shell.classify`, which takes the branches of `Shell.dispatch` on
//! a shell bound to the same volume, PATH and working directory. It checks a utility's
//! arguments with `Shell.probeArguments`, which runs the utility's own parser until its first
//! read, write or file request. Nothing in the script runs.
//!
//! A command whose name comes from an expansion, or whose resolution depends on state that
//! only running reveals, is `dynamic`, with the reason. Inspection never guesses such a
//! name. The state it tracks in source order is the working directory, functions, PATH,
//! aliases, `enable`, `hash`, POSIX mode and files earlier commands may write. A loop
//! applies its body's changes before its first command, and a function body takes the
//! worst state anywhere in the script, since either may run at any later point.
//!
//! Every walk uses an explicit stack bounded by `max_items`, with no recursion.
const std = @import("std");
const files = @import("files");
const syntax = @import("syntax.zig");
const interp = @import("interp.zig");
const expand = @import("expand.zig");
const builtins = @import("builtins.zig");
const utils = @import("utils");
const curl = @import("curl.zig");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Shell = interp.Shell;
const Command = syntax.Command;

pub const Error = interp.Error;

/// The most commands one report lists, then `Limit`.
pub const max_commands = 4096;
/// The most pending walk items, nested constructs and substitutions together, then `Limit`.
const max_items = 4096;

/// What runs a command: a builtin, a function of the script, a utility the shell provides, a
/// registered tool, the host's `sh.command` (or status 127 in `exec`), or a name only
/// running can resolve. `redirection` is a command of redirections and assignments alone.
pub const Kind = enum { builtin, function, utility, tool, unknown, dynamic, redirection };

/// Why a command is `dynamic`.
pub const Reason = enum {
    /// The name comes from an expansion, a pattern or a substitution.
    expansion,
    /// A function of that name may or may not exist when the command runs.
    function,
    /// Alias expansion may replace the name.
    alias,
    /// A file on the volume runs, whose commands inspection does not read.
    script,
    /// The name is a path that names no utility.
    path,
    /// The working directory is unknown.
    directory,
    /// An earlier command may create the file the name resolves to.
    files,
    /// PATH, `hash` or `enable` changed how the name resolves.
    search,
    /// `eval`, `source` or `.` ran text that inspection does not read.
    eval,
    /// The command runs another command, such as `env`, `xargs` or `trap`.
    nested,
    /// POSIX mode changes the order of lookup and turns on aliases.
    posix,
    /// A substitution's text does not parse.
    syntax,
};

/// A path a redirection opens. `allowed` is null when the working directory is unknown.
pub const PathCheck = struct { path: Bytes, write: bool, allowed: ?bool };

/// A URL among a command's static arguments, and whether the network grant allows its host.
pub const UrlCheck = struct { url: Bytes, allowed: bool };

/// One command the script can run, in source order.
pub const Entry = struct {
    line: u32,
    /// Null when the name comes from an expansion.
    name: ?Bytes,
    /// The arguments after quote removal, or null when any word expands.
    argv: ?[]const Bytes,
    kind: Kind,
    reason: ?Reason = null,
    /// Whether the utility takes its arguments, or null when not a utility with static
    /// arguments, or when the utility runs other commands.
    options: ?bool = null,
    paths: []const PathCheck = &.{},
    urls: []const UrlCheck = &.{},
};

/// Where the script stops parsing, with the token bash names.
pub const Failure = struct { line: u32, token: Bytes };

pub const Report = struct {
    /// Every command parsed. False when a syntax error ends the script early.
    complete: bool,
    syntax: ?Failure,
    commands: []const Entry,

    /// Whether the whole script can run here: it parses, no command is dynamic or unknown,
    /// every utility takes its arguments, and the grants allow every path and URL.
    pub fn runnable(r: *const Report) bool {
        assert(r.commands.len <= max_commands);
        if (!r.complete) return false;
        for (r.commands) |c| {
            if (c.kind == .dynamic or c.kind == .unknown) return false;
            if (c.options == false) return false;
            for (c.paths) |p| if (p.allowed != true) return false;
            for (c.urls) |u| if (!u.allowed) return false;
        }
        assert(r.complete);
        return true;
    }

    /// Writes the report as JSON in the SDKs' wire shape.
    pub fn write(r: *const Report, w: *std.Io.Writer) std.Io.Writer.Error!void {
        assert(r.commands.len <= max_commands);
        try w.print("{{\"complete\":{},\"runnable\":{},\"syntax\":", .{ r.complete, r.runnable() });
        if (r.syntax) |s| {
            try w.print("{{\"line\":{d},\"token\":{f}}}", .{ s.line, std.json.fmt(s.token, .{}) });
        } else try w.writeAll("null");
        try w.writeAll(",\"commands\":[");
        for (r.commands, 0..) |c, i| {
            if (i != 0) try w.writeByte(',');
            try writeEntry(&c, w);
        }
        try w.writeAll("]}");
    }
};

fn writeEntry(c: *const Entry, w: *std.Io.Writer) std.Io.Writer.Error!void {
    assert(c.paths.len <= max_len);
    assert(c.urls.len <= max_len);
    try w.print("{{\"line\":{d},\"name\":{f},\"argv\":{f},\"kind\":\"{s}\",\"reason\":", .{
        c.line, std.json.fmt(c.name, .{}), std.json.fmt(c.argv, .{}), @tagName(c.kind),
    });
    if (c.reason) |r| try w.print("\"{s}\"", .{@tagName(r)}) else try w.writeAll("null");
    try w.print(",\"options\":{f},\"paths\":[", .{std.json.fmt(c.options, .{})});
    for (c.paths, 0..) |p, i| {
        if (i != 0) try w.writeByte(',');
        try w.print("{{\"path\":{f},\"access\":\"{s}\",\"allowed\":{f}}}", .{
            std.json.fmt(p.path, .{}),
            if (p.write) "write" else "read",
            std.json.fmt(p.allowed, .{}),
        });
    }
    try w.writeAll("],\"urls\":[");
    for (c.urls, 0..) |u, i| {
        if (i != 0) try w.writeByte(',');
        try w.print("{{\"url\":{f},\"allowed\":{}}}", .{ std.json.fmt(u.url, .{}), u.allowed });
    }
    try w.writeAll("]}");
}

/// The host's answers about names and hosts that the shell cannot know.
pub const Options = struct {
    context: ?*anyopaque = null,
    /// Whether the runtime answers the tool `name`, which `sh.command` would not receive.
    registered: ?*const fn (?*anyopaque, Bytes) bool = null,
    /// Whether the network grant allows `url`. Null leaves URLs out of the report.
    url: ?*const fn (?*anyopaque, Bytes) bool = null,
    /// Whether the host runs each command `pythonCommand` names in the runtime, which then
    /// reports as a utility.
    python: bool = false,
};

/// Whether a host with Python runs `argv` itself: `python` or `python3` with `-c` and a
/// source, `-m` and a module, `-` or nothing for a script on stdin, or a script's path. Any
/// other option goes to the host. The SDK's host and inspection both decide by this function.
pub fn pythonCommand(argv: []const Bytes) bool {
    assert(argv.len <= max_len);
    if (argv.len == 0) return false;
    if (!eql(argv[0], "python") and !eql(argv[0], "python3")) return false;
    if (argv.len == 1) return true;
    const flag = argv[1];
    if (eql(flag, "-c") or eql(flag, "-m")) return argv.len >= 3;
    assert(argv.len >= 2);
    return eql(flag, "-") or (flag.len > 0 and flag[0] != '-');
}

/// Where a walk changes the state it tracks: a subshell restores it, a branch or a loop
/// forgets a directory it changed, and a function body starts from the worst state.
const Scope = union(enum) {
    subshell,
    branch,
    loop: *const Command,
    function,
};

/// A simple command, or a compound command's redirections, and whether it runs exactly once
/// in source order at the top of the script.
const Site = struct { cmd: *const Command, straight: bool };

const Event = union(enum) {
    simple: Site,
    compound: Site,
    define: struct { name: Bytes, straight: bool },
    enter: Scope,
    leave: Scope,
    /// The variable of a `for` or `select` loop, which each iteration assigns.
    loop_name: Bytes,
    /// A substitution's text failed to parse at this line.
    unparsed: u32,
};

const Item = union(enum) {
    list: struct { cmds: []const Command, i: u32, straight: bool, chained: bool = false },
    event: Event,
    /// A substitution's commands, parsed when the walk reaches them.
    text: struct { text: Bytes, line: u32 },
};

/// Visits every command of a tree in the order it would first run, substitutions before the
/// command that holds them, with the scopes around each construct.
const Walker = struct {
    arena: Allocator,
    stack: std.ArrayList(Item) = .empty,

    fn init(arena: Allocator, cmds: []const Command, straight: bool) Error!Walker {
        assert(cmds.len <= max_len);
        var w: Walker = .{ .arena = arena };
        try w.push(.{ .list = .{ .cmds = cmds, .i = 0, .straight = straight } });
        assert(w.stack.items.len == 1);
        return w;
    }

    fn push(w: *Walker, item: Item) Error!void {
        assert(w.stack.items.len <= max_items);
        if (w.stack.items.len == max_items) return error.Limit;
        try w.stack.append(w.arena, item);
    }

    fn event(w: *Walker, e: Event) Error!void {
        assert(w.stack.items.len <= max_items);
        return w.push(.{ .event = e });
    }

    /// Pushes `cmds` inside `scope`, so the walk enters, visits and leaves in that order.
    fn scoped(w: *Walker, scope: Scope, cmds: []const Command, straight: bool) Error!void {
        assert(cmds.len <= max_len);
        try w.event(.{ .leave = scope });
        try w.push(.{ .list = .{ .cmds = cmds, .i = 0, .straight = straight } });
        try w.event(.{ .enter = scope });
    }

    fn next(w: *Walker) Error!?Event {
        assert(w.stack.items.len <= max_items);
        for (0..max_len) |_| {
            const item = w.stack.pop() orelse return null;
            switch (item) {
                .event => |e| return e,
                .text => |t| try w.parse(t.text, t.line),
                .list => |l| {
                    if (l.i >= l.cmds.len) continue;
                    const cmd = &l.cmds[l.i];
                    const ends = cmd.next == .seq or cmd.next == .end or cmd.next == .background;
                    const cond = cmd.next == .and_if or cmd.next == .or_if;
                    var rest = l;
                    rest.i += 1;
                    rest.chained = !ends and (l.chained or cond);
                    try w.push(.{ .list = rest });
                    const prev: syntax.Link = if (l.i > 0) l.cmds[l.i - 1].next else .end;
                    try w.command(cmd, l.straight, l.chained, prev);
                },
            }
        }
        unreachable;
    }

    /// Pushes one command of a list: a pipeline stage or a background command runs in a
    /// subshell, and a command after `&&` or `||` may not run.
    fn command(
        w: *Walker,
        cmd: *const Command,
        straight: bool,
        chained: bool,
        prev: syntax.Link,
    ) Error!void {
        assert(w.stack.items.len <= max_items);
        const piped = cmd.next == .pipe or cmd.next == .pipe_both or
            prev == .pipe or prev == .pipe_both;
        const sub = piped or cmd.next == .background or cmd.coproc != null;
        const scope: ?Scope = if (sub) .subshell else if (chained) .branch else null;
        const here = straight and scope == null;
        assert(!here or !sub);
        if (scope) |s| try w.event(.{ .leave = s });
        try w.body(cmd, here);
        try w.subs(cmd);
        if (scope) |s| try w.event(.{ .enter = s });
    }

    /// Pushes what a command runs inside it, after its own substitutions.
    fn body(w: *Walker, cmd: *const Command, here: bool) Error!void {
        assert(w.stack.items.len <= max_items);
        const site: Site = .{ .cmd = cmd, .straight = here };
        switch (cmd.kind) {
            .simple => return w.event(.{ .simple = site }),
            .group => |cmds| try w.push(.{ .list = .{ .cmds = cmds, .i = 0, .straight = here } }),
            .subshell => |cmds| try w.scoped(.subshell, cmds, false),
            .@"if" => |f| {
                if (f.otherwise) |cmds| try w.scoped(.branch, cmds, false);
                var k: u32 = @intCast(f.clauses.len);
                while (k > 0) {
                    k -= 1;
                    try w.scoped(.branch, f.clauses[k].body, false);
                    try w.scoped(.branch, f.clauses[k].cond, false);
                }
            },
            .loop => |l| {
                try w.event(.{ .leave = .{ .loop = cmd } });
                try w.push(.{ .list = .{ .cmds = l.body, .i = 0, .straight = false } });
                try w.push(.{ .list = .{ .cmds = l.cond, .i = 0, .straight = false } });
                try w.event(.{ .enter = .{ .loop = cmd } });
            },
            .@"for" => |l| {
                try w.event(.{ .leave = .{ .loop = cmd } });
                try w.push(.{ .list = .{ .cmds = l.body, .i = 0, .straight = false } });
                try w.event(.{ .loop_name = l.name });
                try w.event(.{ .enter = .{ .loop = cmd } });
            },
            .arith_for => |l| try w.scoped(.{ .loop = cmd }, l.body, false),
            .case => |c| {
                var k: u32 = @intCast(c.items.len);
                while (k > 0) {
                    k -= 1;
                    try w.scoped(.branch, c.items[k].body, false);
                }
            },
            .function => |f| {
                try w.scoped(.function, f.body[0..1], false);
                return w.event(.{ .define = .{ .name = f.name, .straight = here } });
            },
            .cond, .arith => {},
        }
        try w.event(.{ .compound = site });
    }

    /// Pushes the substitutions a command runs before it expands its words, each in the
    /// subshell that runs it, as `Shell.collect` lists them.
    fn subs(w: *Walker, cmd: *const Command) Error!void {
        assert(w.stack.items.len <= max_items);
        const a = w.arena;
        var list: std.ArrayList(interp.SubText) = .empty;
        for (cmd.redirects) |r| {
            try interp.substitutionTexts(a, r.target.raw, false, &list);
            if (r.heredoc) |h| if (!h.quoted) try interp.substitutionTexts(a, h.body, true, &list);
        }
        switch (cmd.kind) {
            .simple => |words| for (words) |x| try interp.substitutionTexts(a, x.raw, false, &list),
            .@"for" => |f| for (f.words orelse &.{}) |x| {
                try interp.substitutionTexts(a, x.raw, false, &list);
            },
            .case => |c| {
                try interp.substitutionTexts(a, c.word.raw, false, &list);
                for (c.items) |item| for (item.patterns) |x| {
                    try interp.substitutionTexts(a, x.raw, false, &list);
                };
            },
            .cond => |tokens| for (tokens) |t| if (!t.op) {
                try interp.substitutionTexts(a, t.word.raw, false, &list);
            },
            .arith => |text| try interp.substitutionTexts(a, text, true, &list),
            .arith_for => |f| for ([_]Bytes{ f.init, f.cond, f.step }) |text| {
                try interp.substitutionTexts(a, text, true, &list);
            },
            else => {},
        }
        var k: u32 = @intCast(list.items.len);
        while (k > 0) {
            k -= 1;
            const sub = list.items[k];
            // A `${ cmd; }` runs in the shell itself, so its changes may outlast it.
            const scope: Scope = if (sub.current) .branch else .subshell;
            try w.event(.{ .leave = scope });
            try w.push(.{ .text = .{ .text = sub.text, .line = cmd.line } });
            try w.event(.{ .enter = scope });
        }
    }

    /// Parses a substitution as the interpreter parses it when it runs, and pushes its
    /// commands. A syntax error pushes the line, after the commands before it.
    fn parse(w: *Walker, text: Bytes, line: u32) Error!void {
        assert(text.len <= max_len);
        assert(w.stack.items.len <= max_items);
        var p = syntax.Parser.init(w.arena, text);
        p.nested = true;
        p.lex.line = @max(line, 1);
        var lists: std.ArrayList([]const Command) = .empty;
        var failed = false;
        for (0..text.len + 2) |_| {
            const cmds = p.next() catch |e| {
                if (e != error.Syntax) return e;
                failed = true;
                break;
            } orelse break;
            try lists.append(w.arena, cmds);
        }
        if (failed) try w.event(.{ .unparsed = @max(p.failure.line, line) });
        var k: u32 = @intCast(lists.items.len);
        while (k > 0) {
            k -= 1;
            try w.push(.{ .list = .{ .cmds = lists.items[k], .i = 0, .straight = false } });
        }
    }
};

/// What a part of the script may change wherever it runs.
const Effects = struct {
    cd: bool = false,
    search: bool = false,
    enabled: bool = false,
    posix: bool = false,
    blind: bool = false,
    wrote: bool = false,
    cdpath: bool = false,
    /// `shopt` may turn on alias expansion.
    aliases: bool = false,

    fn merge(e: *Effects, o: Effects) void {
        assert(@sizeOf(Effects) == 8);
        inline for (@typeInfo(Effects).@"struct".field_names) |name| {
            @field(e, name) = @field(e, name) or @field(o, name);
        }
        assert(e.cd or !o.cd);
    }
};

/// What the commands before this point changed, as far as inspection can tell.
const State = struct {
    /// Null when unknown.
    cwd: ?Bytes,
    search: bool = false,
    enabled: bool = false,
    posix: bool = false,
    blind: bool = false,
    wrote: bool = false,
    cdpath: bool = false,

    fn apply(s: *State, e: Effects) void {
        assert(s.cwd == null or s.cwd.?.len > 0);
        if (e.cd) s.cwd = null;
        s.search = s.search or e.search;
        s.enabled = s.enabled or e.enabled;
        s.posix = s.posix or e.posix;
        s.blind = s.blind or e.blind;
        s.wrote = s.wrote or e.wrote;
        s.cdpath = s.cdpath or e.cdpath;
        assert(!e.blind or s.blind);
    }
};

/// A simple command's words as inspection reads them: leading assignments, then the name
/// and arguments after quote removal when no word expands.
const Words = struct {
    assigns: []const syntax.Word,
    rest: []const syntax.Word,
    /// Null when the name expands.
    name: ?Bytes = null,
    /// Null when any word expands.
    argv: ?[]const Bytes = null,
};

/// The definitions of one function name: those that run once in order at the top of the
/// script, and the others, which `unset` counts among too.
const Def = struct { straight: u32 = 0, other: u32 = 0 };

/// Builtins that run another command in the current shell, and the ones that change what
/// inspection tracks when they do.
const changers = std.StaticStringMap(void).initComptime(.{
    .{"cd"},      .{"pushd"},   .{"popd"},    .{"eval"},      .{"source"},  .{"."},
    .{"set"},     .{"shopt"},   .{"alias"},   .{"unalias"},   .{"enable"},  .{"hash"},
    .{"unset"},   .{"export"},  .{"declare"}, .{"typeset"},   .{"local"},   .{"readonly"},
    .{"read"},    .{"printf"},  .{"mapfile"}, .{"readarray"}, .{"getopts"}, .{"let"},
    .{"command"}, .{"builtin"}, .{"exec"},    .{"trap"},
});

/// Builtins whose arguments may name a variable they assign.
const assigners = std.StaticStringMap(void).initComptime(.{
    .{"export"}, .{"declare"}, .{"typeset"},   .{"local"},   .{"readonly"}, .{"read"},
    .{"printf"}, .{"mapfile"}, .{"readarray"}, .{"getopts"}, .{"let"},
});

/// Reads a word without expanding it. Returns false for any word that expands: a parameter,
/// a substitution, a pattern, a tilde or a brace list.
fn static(a: Allocator, raw: Bytes) Error!bool {
    assert(raw.len <= max_len);
    var i: u32 = 0;
    var dq = false;
    var brace = false;
    while (i < raw.len) {
        const c = raw[i];
        const n: u8 = if (i + 1 < raw.len) raw[i + 1] else 0;
        if (c == '\\') {
            i += 2;
        } else if (c == '\'' and !dq) {
            const end = std.mem.findScalarPos(u8, raw, i + 1, '\'') orelse return false;
            i = @intCast(end + 1);
        } else if (c == '"') {
            dq = !dq;
            i += 1;
        } else if (c == '$' and n == '\'' and !dq) {
            i = syntax.skipOne(raw, i, false) catch return false;
        } else if (c == '$' or c == '`') {
            return false;
        } else if (!dq and std.mem.findScalar(u8, "*?[~()", c) != null) {
            return false;
        } else {
            brace = brace or (c == '{' and !dq);
            i += 1;
        }
    }
    if (!brace) return true;
    const list = expand.braces(a, raw) catch return false;
    assert(list.len > 0);
    return list.len == 1;
}

/// Whether `name` runs a stream utility, which takes only standard input and resolved
/// operands and so writes no file (`utils/root.zig`). BSD base64's `-o` is the exception,
/// which the shell opens as a redirection.
fn pure(name: Bytes) bool {
    assert(name.len <= max_len);
    // An empty name, as in `''`, finds no command.
    if (std.mem.findScalar(u8, name, '/') != null or eql(name, "base64")) return false;
    if (builtins.findTool(name) != null or builtins.findRunner(name) != null) return false;
    return utils.stream(name);
}

/// Whether `name` may write files its arguments do not name: a copy of a directory's
/// contents, a checkout, an awk or sed program's own output files, or a temporary name.
fn computes(name: Bytes) bool {
    assert(name.len <= max_len);
    const slash = std.mem.findScalarLast(u8, name, '/');
    const base = if (slash) |k| name[k + 1 ..] else name;
    assert(base.len <= name.len);
    if (base.len == 0) return true;
    const writers = [_]Bytes{ "cp", "mv", "git", "awk", "gawk", "mawk", "nawk", "sed", "mktemp" };
    for (writers) |n| if (eql(base, n)) return true;
    // A command that is not the shell's own may be any program.
    return !pure(base) and builtins.findTool(base) == null and builtins.findRunner(base) == null;
}

/// The variable an argument of an assigning builtin names, such as `PATH` in `PATH=/bin`.
fn assigned(arg: Bytes) Bytes {
    assert(arg.len <= max_len);
    var end: u32 = 0;
    while (end < arg.len and (std.ascii.isAlphanumeric(arg[end]) or arg[end] == '_')) end += 1;
    assert(end <= arg.len);
    return arg[0..end];
}

fn eql(a: Bytes, b: Bytes) bool {
    assert(a.len <= max_len);
    assert(b.len <= max_len);
    return std.mem.eql(u8, a, b);
}

/// The names a script assigns that change what inspection tracks.
fn variable(name: Bytes, e: *Effects) void {
    assert(name.len <= max_len);
    if (eql(name, "PATH")) e.search = true;
    if (eql(name, "CDPATH")) e.cdpath = true;
    if (eql(name, "POSIXLY_CORRECT")) e.posix = true;
    assert(!eql(name, "PATH") or e.search);
}

/// The effects of a builtin of `changers` with static arguments.
fn builtinEffects(name: Bytes, args: []const Bytes, e: *Effects) void {
    assert(name.len > 0);
    assert(args.len <= max_len);
    if (eql(name, "cd") or eql(name, "pushd") or eql(name, "popd")) e.cd = true;
    if (eql(name, "eval") or eql(name, "source") or eql(name, ".")) e.blind = true;
    if (eql(name, "enable") and args.len > 0) e.enabled = true;
    for (args) |arg| {
        if (eql(name, "set") and std.mem.find(u8, arg, "posix") != null) e.posix = true;
        if (eql(name, "shopt") and eql(arg, "expand_aliases")) e.aliases = true;
        const option = arg.len > 1 and arg[0] == '-';
        if (eql(name, "hash") and option and std.mem.findScalar(u8, arg, 'p') != null) {
            e.search = true;
        }
        if (assigners.has(name) or eql(name, "unset")) variable(assigned(arg), e);
    }
    const runs = eql(name, "command") or eql(name, "builtin") or eql(name, "exec");
    if (!runs) return;
    // The command runs in this shell, so one of `changers` changes its state.
    for (args) |arg| {
        if (arg.len > 1 and arg[0] == '-') {
            if (eql(name, "command") and std.mem.findAny(u8, arg, "vV") != null) return;
            continue;
        }
        if (changers.has(arg)) e.blind = true;
        return;
    }
}

const Inspector = struct {
    sh: *Shell,
    arena: Allocator,
    options: Options,
    /// The volume the script's files live on, which classification reads and never changes.
    real: ?*files.Volume,
    /// An empty volume that refuses every request, so a probed utility stops at its first.
    probe: *files.Volume,
    start: Bytes,
    defs: std.StringHashMapUnmanaged(Def) = .empty,
    aliases: std.StringHashMapUnmanaged(void) = .empty,
    /// Some `alias` names an expansion, so any name may be an alias.
    alias_any: bool = false,
    /// The static arguments of every command that may write files it names, anywhere in
    /// the script. Such a command creates no file whose name none of them holds.
    named: std.ArrayList(Bytes) = .empty,
    /// Some `unset` names an expansion, so any function may be gone.
    unset_any: bool = false,
    /// The effects of the whole script, and of every function body together.
    global: Effects = .{},
    calls: Effects = .{},
    state: State,
    saved: std.ArrayList(State) = .empty,
    /// The functions straight-line code defined so far.
    defined: std.StringHashMapUnmanaged(void) = .empty,
    /// The paths static redirections wrote so far.
    written: std.ArrayList(Bytes) = .empty,
    entries: std.ArrayList(Entry) = .empty,

    /// Reads a simple command's words.
    fn words(ins: *Inspector, raw: []const syntax.Word) Error!Words {
        assert(raw.len <= max_len);
        var k: u32 = 0;
        while (k < raw.len and Shell.assignEq(raw[k].raw) != null) k += 1;
        var out: Words = .{ .assigns = raw[0..k], .rest = raw[k..] };
        if (out.rest.len == 0) return out;
        if (!try static(ins.arena, out.rest[0].raw)) return out;
        const first = try expand.argFields(ins.sh, ins.arena, &.{}, out.rest[0..1]);
        if (first.len != 1) return out;
        out.name = first[0];
        for (out.rest) |w| if (!try static(ins.arena, w.raw)) return out;
        out.argv = try expand.argFields(ins.sh, ins.arena, &.{}, out.rest);
        assert(out.argv.?.len >= 1);
        return out;
    }

    /// What a simple command may change, before inspection knows what runs it.
    fn effects(ins: *Inspector, cmd: *const Command, w: Words) Error!Effects {
        assert(cmd.kind == .simple);
        assert(w.assigns.len + w.rest.len == cmd.kind.simple.len);
        var e: Effects = .{ .wrote = try ins.expandedWrites(cmd) };
        for (cmd.kind.simple) |x| {
            const raw = x.raw;
            if (std.mem.find(u8, raw, "${PATH=") != null) e.search = true;
            if (std.mem.find(u8, raw, "${PATH:=") != null) e.search = true;
        }
        if (w.rest.len == 0) {
            for (w.assigns) |x| variable(assigned(x.raw), &e);
            return e;
        }
        const name = w.name orelse {
            // An expanded name may be any builtin, `cd` and `eval` among them.
            e.blind = true;
            e.wrote = true;
            return e;
        };
        if (changers.has(name)) {
            if (w.argv) |argv| builtinEffects(name, argv[1..], &e) else e.blind = true;
        }
        if (eql(name, "alias") and w.argv == null) e.blind = true;
        if (builtins.find(name) == null and !pure(name)) {
            if (w.argv == null or computes(name)) e.wrote = true;
        }
        if (ins.defs.contains(name)) e.merge(ins.calls);
        return e;
    }

    /// Records the facts of the whole script that classification reads, before the walk.
    fn survey(ins: *Inspector, roots: []const []const Command) Error!void {
        assert(ins.entries.items.len == 0);
        var w = try walkLists(ins.arena, roots);
        var depth: u32 = 0;
        for (0..max_len) |_| {
            const e = try w.next() orelse break;
            switch (e) {
                .define => |d| {
                    const slot = try ins.defs.getOrPutValue(ins.arena, d.name, .{});
                    if (d.straight) slot.value_ptr.straight += 1 else slot.value_ptr.other += 1;
                },
                .enter => |s| depth += @intFromBool(s == .function),
                .leave => |s| depth -= @intFromBool(s == .function),
                else => {
                    const found = try ins.facts(e, true);
                    ins.global.merge(found);
                    if (depth > 0) ins.calls.merge(found);
                },
            }
        }
        assert(depth == 0);
    }

    /// What a survey or a loop's scan learns from one event. With `record`, it also notes
    /// the names `alias` defines and the functions `unset` may remove.
    fn facts(ins: *Inspector, e: Event, record: bool) Error!Effects {
        assert(ins.entries.items.len <= max_commands);
        var found: Effects = .{};
        switch (e) {
            .simple => |site| {
                const w = try ins.words(site.cmd.kind.simple);
                found = try ins.effects(site.cmd, w);
                // A survey counts every write: a function body may run at any later point.
                if (record and try ins.staticWrites(site.cmd)) found.wrote = true;
                if (record) try ins.names(w);
                if (record) try ins.creates(w);
            },
            .compound => |site| {
                found = try ins.compoundEffects(site.cmd);
                if (record and try ins.staticWrites(site.cmd)) found.wrote = true;
            },
            .loop_name => |n| variable(n, &found),
            else => {},
        }
        assert(!found.blind or e == .simple);
        return found;
    }

    /// Notes the aliases a command defines and the functions it may unset.
    fn names(ins: *Inspector, w: Words) Error!void {
        assert(w.rest.len <= max_len);
        const name = w.name orelse return;
        const is_alias = eql(name, "alias");
        const is_unset = eql(name, "unset");
        if (!is_alias and !is_unset) return;
        const argv = w.argv orelse {
            if (is_alias) ins.alias_any = true;
            if (is_unset) ins.unset_any = true;
            return;
        };
        for (argv[1..]) |arg| {
            if (arg.len == 0 or arg[0] == '-') continue;
            const key = arg[0 .. std.mem.findScalar(u8, arg, '=') orelse arg.len];
            if (is_alias) try ins.aliases.put(ins.arena, key, {});
            if (!is_unset) continue;
            const slot = try ins.defs.getOrPutValue(ins.arena, key, .{});
            slot.value_ptr.other += 1;
        }
    }

    /// Notes the arguments of a command that may write the files they name.
    fn creates(ins: *Inspector, w: Words) Error!void {
        assert(w.rest.len <= max_len);
        const name = w.name orelse return;
        const argv = w.argv orelse return;
        assert(argv.len > 0);
        if (builtins.find(name) != null or pure(name)) return;
        try ins.named.appendSlice(ins.arena, argv[1..]);
    }

    /// Whether a command that names its files may have written `full`: an argument holds
    /// its base name.
    fn mayName(ins: *const Inspector, full: Bytes) bool {
        assert(full.len > 0);
        const slash = std.mem.findScalarLast(u8, full, '/');
        const base = if (slash) |k| full[k + 1 ..] else full;
        assert(std.mem.findScalar(u8, base, '/') == null);
        if (base.len == 0) return false;
        for (ins.named.items) |arg| if (std.mem.find(u8, arg, base) != null) return true;
        return false;
    }

    /// A compound command's redirections write a file whose name expands.
    fn compoundEffects(ins: *Inspector, cmd: *const Command) Error!Effects {
        assert(cmd.kind != .simple);
        return .{ .wrote = try ins.expandedWrites(cmd) };
    }

    /// Whether a command's redirections write a file whose name expands. A static path
    /// joins `written`, so only a path that expands may be any file.
    fn expandedWrites(ins: *Inspector, cmd: *const Command) Error!bool {
        assert(cmd.redirects.len <= max_len);
        for (cmd.redirects) |r| {
            if (opens(r) == true and !try static(ins.arena, r.target.raw)) return true;
        }
        assert(ins.entries.items.len <= max_commands);
        return false;
    }

    /// Whether a command's redirections write a file whose name does not expand.
    fn staticWrites(ins: *Inspector, cmd: *const Command) Error!bool {
        assert(ins.written.items.len <= max_len);
        var any = false;
        for (cmd.redirects) |r| {
            if (opens(r) != true or !try static(ins.arena, r.target.raw)) continue;
            any = true;
        }
        return any;
    }

    fn walkLists(arena: Allocator, roots: []const []const Command) Error!Walker {
        assert(roots.len <= max_len);
        var w: Walker = .{ .arena = arena };
        var k: u32 = @intCast(roots.len);
        while (k > 0) {
            k -= 1;
            try w.push(.{ .list = .{ .cmds = roots[k], .i = 0, .straight = true } });
        }
        assert(w.stack.items.len == roots.len);
        return w;
    }

    /// The effects anywhere in a loop, which apply before its first iteration since any
    /// later one sees them. Static writes join `written`.
    fn loopEffects(ins: *Inspector, cmd: *const Command) Error!Effects {
        assert(cmd.kind == .loop or cmd.kind == .@"for" or cmd.kind == .arith_for);
        var w = try Walker.init(ins.arena, cmd[0..1], false);
        var all: Effects = .{};
        for (0..max_len) |_| {
            const e = try w.next() orelse break;
            all.merge(try ins.facts(e, false));
            const site = switch (e) {
                .simple, .compound => |s| s,
                else => continue,
            };
            for (try ins.redirects(site.cmd)) |p| try ins.note(p);
        }
        return all;
    }

    /// Visits the script in source order and records an entry for each command.
    fn walk(ins: *Inspector, roots: []const []const Command) Error!void {
        assert(ins.saved.items.len == 0);
        var w = try walkLists(ins.arena, roots);
        for (0..max_len) |_| {
            const e = try w.next() orelse break;
            switch (e) {
                .simple => |site| try ins.simple(site),
                .compound => |site| try ins.compound(site),
                .define => |d| if (d.straight) try ins.defined.put(ins.arena, d.name, {}),
                .enter => |s| try ins.enter(s),
                .leave => |s| ins.leave(s),
                .loop_name => |n| {
                    var x: Effects = .{};
                    variable(n, &x);
                    ins.state.apply(x);
                },
                .unparsed => |line| try ins.add(.{
                    .line = line,
                    .name = null,
                    .argv = null,
                    .kind = .dynamic,
                    .reason = .syntax,
                }),
            }
        }
        assert(ins.saved.items.len == 0);
    }

    fn enter(ins: *Inspector, s: Scope) Error!void {
        assert(ins.saved.items.len < max_items);
        try ins.saved.append(ins.arena, ins.state);
        switch (s) {
            .subshell, .branch => {},
            .loop => |cmd| ins.state.apply(try ins.loopEffects(cmd)),
            .function => {
                var worst: State = .{ .cwd = ins.start, .cdpath = ins.state.cdpath };
                worst.apply(ins.global);
                ins.state = worst;
            },
        }
    }

    /// A subshell keeps only the files it wrote, and a branch or a loop that may have
    /// changed the directory leaves it unknown.
    fn leave(ins: *Inspector, s: Scope) void {
        assert(ins.saved.items.len > 0);
        const saved = ins.saved.pop().?;
        switch (s) {
            .subshell => {
                const wrote = ins.state.wrote;
                ins.state = saved;
                ins.state.wrote = saved.wrote or wrote;
            },
            .function => ins.state = saved,
            .branch, .loop => {
                const now = ins.state.cwd;
                const same = if (now != null and saved.cwd != null)
                    eql(now.?, saved.cwd.?)
                else
                    now == null and saved.cwd == null;
                if (!same) ins.state.cwd = null;
            },
        }
    }

    fn add(ins: *Inspector, entry: Entry) Error!void {
        assert(entry.line <= max_len);
        if (ins.entries.items.len == max_commands) return error.Limit;
        try ins.entries.append(ins.arena, entry);
        assert(ins.entries.items.len <= max_commands);
    }

    /// Adds a static path a redirection writes to `written`. A relative path under an
    /// unknown directory may land anywhere.
    fn note(ins: *Inspector, p: PathCheck) Error!void {
        assert(p.path.len <= max_len);
        if (!p.write) return;
        if (p.allowed == null) {
            ins.state.wrote = true;
            return;
        }
        try ins.written.append(ins.arena, p.path);
    }

    fn compound(ins: *Inspector, site: Site) Error!void {
        assert(site.cmd.kind != .simple);
        ins.state.apply(try ins.compoundEffects(site.cmd));
        const paths = try ins.redirects(site.cmd);
        for (paths) |p| try ins.note(p);
        if (paths.len == 0) return;
        try ins.add(.{
            .line = site.cmd.line,
            .name = null,
            .argv = &.{},
            .kind = .redirection,
            .paths = paths,
        });
    }

    fn simple(ins: *Inspector, site: Site) Error!void {
        const cmd = site.cmd;
        assert(cmd.kind == .simple);
        const w = try ins.words(cmd.kind.simple);
        var e = try ins.effects(cmd, w);
        const paths = try ins.redirects(cmd);
        for (paths) |p| try ins.note(p);
        const line = cmd.line;
        if (w.rest.len == 0) {
            ins.state.apply(e);
            if (paths.len == 0) return;
            return ins.add(.{
                .line = line,
                .name = null,
                .argv = &.{},
                .kind = .redirection,
                .paths = paths,
            });
        }
        const name = w.name orelse {
            ins.state.apply(e);
            const entry: Entry = .{ .line = line, .name = null, .argv = null, .kind = .dynamic };
            var copy = entry;
            copy.reason = .expansion;
            copy.paths = paths;
            return ins.add(copy);
        };
        const found = try ins.resolve(site, name, w);
        var entry: Entry = .{
            .line = line,
            .name = name,
            .argv = w.argv,
            .kind = found.kind,
            .reason = found.reason,
            .paths = paths,
            .urls = try ins.urls(w.argv),
        };
        if (found.kind == .utility) if (w.argv) |argv| {
            entry.options = try ins.probeArgs(argv);
        };
        try ins.add(entry);
        // A tool or the host answers with streams and writes no file but its redirections'.
        if (found.kind == .tool or found.kind == .unknown) e.wrote = try ins.expandedWrites(cmd);
        if (found.kind != .function and found.kind != .tool and found.kind != .unknown) {
            if (nests(name, w.argv)) |reason| try ins.add(.{
                .line = line,
                .name = null,
                .argv = null,
                .kind = .dynamic,
                .reason = reason,
            });
        }
        if (found.kind == .builtin and eql(name, "cd")) {
            e.cd = false;
            ins.state.cwd = try ins.cd(w.argv);
        }
        ins.state.apply(e);
    }

    const Found = struct { kind: Kind, reason: ?Reason = null };

    fn dynamic(reason: Reason) Found {
        assert(@backingInt(reason) <= @backingInt(Reason.syntax));
        const found: Found = .{ .kind = .dynamic, .reason = reason };
        assert(found.kind == .dynamic);
        return found;
    }

    /// What runs a command with the static name `name`.
    fn resolve(ins: *Inspector, site: Site, name: Bytes, w: Words) Error!Found {
        assert(name.len <= max_len);
        const s = ins.state;
        if (s.blind) return dynamic(.eval);
        if (s.posix) return dynamic(.posix);
        const aliasing = ins.global.aliases or ins.global.posix;
        if (aliasing and (ins.alias_any or ins.aliases.contains(name))) return dynamic(.alias);
        if (ins.defs.get(name)) |def| {
            if (ins.unset_any or !site.straight or def.other > 0) return dynamic(.function);
            if (ins.defined.contains(name)) return .{ .kind = .function };
            // Only straight-line definitions further on exist, so none runs here yet.
        }
        const sh = ins.sh;
        const mark = sh.temp.end_index;
        defer sh.temp.end_index = mark;
        try ins.chdir(s.cwd);
        const c = try sh.classify(name);
        if (c == .builtin) return if (s.enabled) dynamic(.search) else .{ .kind = .builtin };
        for (w.assigns) |x| if (eql(assigned(x.raw), "PATH")) return dynamic(.search);
        if (s.search) return dynamic(.search);
        if (try ins.depends(name)) |reason| return dynamic(reason);
        return switch (c) {
            .utility => .{ .kind = .utility },
            .script => dynamic(.script),
            .path => dynamic(.path),
            .host, .missing => ins.hosted(name, w.argv),
            .function, .builtin => unreachable,
        };
    }

    /// What answers a command the shell sends to its host: Python or `curl` in the runtime, a
    /// registered tool, or the host itself. The first two verdicts need the arguments. A
    /// command the invocation hides goes to the host first, as `Pass.leaves` in
    /// src/sdk/script.zig sends it.
    fn hosted(ins: *const Inspector, name: Bytes, argv: ?[]const Bytes) Found {
        assert(name.len <= max_len);
        for (ins.sh.hidden) |h| if (eql(h, name)) return .{ .kind = .unknown };
        if (ins.options.python and (eql(name, "python") or eql(name, "python3"))) {
            const args = argv orelse return dynamic(.expansion);
            assert(eql(args[0], name));
            if (pythonCommand(args)) return .{ .kind = .utility };
        }
        if (eql(name, "curl") and ins.registered("net.fetch")) {
            const args = argv orelse return dynamic(.expansion);
            if (curl.parse(args) == .fetch) return .{ .kind = .utility };
        }
        return .{ .kind = if (ins.registered(name)) .tool else .unknown };
    }

    /// Points the shell at `cwd`, or the starting directory when unknown, in the scratch
    /// that the caller's mark releases. `run` restores the shell's own directory.
    fn chdir(ins: *Inspector, cwd: ?Bytes) Error!void {
        const sh = ins.sh;
        assert(ins.start.len > 0);
        sh.env.cwd = try sh.alloc().dupe(u8, cwd orelse ins.start);
        sh.env.phys = null;
        assert(sh.env.cwd.len > 0);
    }

    fn registered(ins: *const Inspector, name: Bytes) bool {
        assert(name.len <= max_len);
        if (name.len == 0) return false;
        const check = ins.options.registered orelse return false;
        return check(ins.options.context, name);
    }

    /// Why the file a name resolves to may differ when the command runs: the working
    /// directory is unknown, or an earlier command may create a file PATH finds first.
    fn depends(ins: *Inspector, name: Bytes) Error!?Reason {
        assert(name.len <= max_len);
        // An empty name, as in `''`, searches nothing.
        if (name.len == 0) return null;
        const sh = ins.sh;
        const a = sh.alloc();
        if (std.mem.findScalar(u8, name, '/') != null) {
            if (name[0] != '/' and ins.state.cwd == null) return .directory;
            const full = try sh.resolve(a, name);
            if (sh.systemUtility(full)) return null;
            return if (ins.mayExist(full)) .files else null;
        }
        // Without PATH, a name runs the file of that name in the working directory.
        const path = if (sh.default_path) "/bin:/usr/bin" else sh.scalar("PATH") orelse "";
        const provided = sh.provides(name);
        var it = std.mem.splitScalar(u8, path, ':');
        for (0..path.len + 1) |_| {
            const entry = it.next() orelse break;
            const dir = if (entry.len == 0) "." else entry;
            if (eql(dir, "/usr/bin") or eql(dir, "/bin")) {
                if (provided) return null;
                continue;
            }
            if (dir[0] != '/' and ins.state.cwd == null) return .directory;
            const full = try sh.resolve(a, try a.print("{s}/{s}", .{ dir, name }));
            if (ins.mayExist(full)) return .files;
        }
        return null;
    }

    /// Whether an earlier command may have created `full`: a static redirection wrote it,
    /// or a command whose writes inspection cannot see ran while its directory is writable.
    fn mayExist(ins: *const Inspector, full: Bytes) bool {
        assert(full.len > 0);
        for (ins.written.items) |p| if (eql(p, full)) return true;
        if (!ins.state.wrote and !ins.mayName(full)) return false;
        const dir = full[0 .. std.mem.findScalarLast(u8, full, '/') orelse 0];
        return files.allows(ins.sh.access.write, if (dir.len == 0) "/" else dir);
    }

    /// The working directory after a `cd` that runs here, or null when only running tells.
    /// A `cd` to a directory that does not exist fails and leaves it.
    fn cd(ins: *Inspector, argv: ?[]const Bytes) Error!?Bytes {
        const args = (argv orelse return null)[1..];
        assert(args.len <= max_len);
        const s = ins.state;
        if (s.cdpath) return null;
        const sh = ins.sh;
        const target = if (args.len == 0)
            sh.scalar("HOME") orelse return s.cwd
        else if (args.len == 1 and args[0].len > 0 and args[0][0] != '-')
            args[0]
        else
            return null;
        if (target.len == 0 or (target[0] != '/' and s.cwd == null)) return null;
        const mark = sh.temp.end_index;
        defer sh.temp.end_index = mark;
        try ins.chdir(s.cwd);
        const full = try sh.resolve(sh.alloc(), target);
        // No command creates or removes a directory outside the write grants, or the root.
        const root = if (ins.real) |t| eql(full, t.rootPath()) else false;
        const made = s.wrote or ins.mayName(full);
        if (made and !root and files.allows(sh.access.write, full)) return null;
        if (!sh.isDir(sh.alloc(), full)) return s.cwd;
        return try ins.arena.dupe(u8, full);
    }

    /// Probes a utility's arguments on an empty volume that refuses every request, and
    /// leaves the shell as it was. Null when the probe runs out of room.
    fn probeArgs(ins: *Inspector, argv: []const Bytes) Error!?bool {
        assert(argv.len > 0);
        const sh = ins.sh;
        assert(!sh.probe);
        const tree = sh.tree;
        const now = sh.now;
        const signal = sh.signal;
        const status = sh.status;
        const mark = sh.temp.end_index;
        defer {
            sh.tree = tree;
            sh.probe = false;
            sh.probed = false;
            sh.now = now;
            sh.signal = signal;
            sh.status = status;
            sh.temp.end_index = mark;
            sh.stderr.data.items.len = 0;
        }
        sh.tree = ins.probe;
        sh.probe = true;
        try ins.chdir(ins.state.cwd);
        return sh.probeArguments(argv) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => null,
        };
    }

    /// The URLs among a command's static arguments, with the network grant's verdict.
    fn urls(ins: *Inspector, argv: ?[]const Bytes) Error![]const UrlCheck {
        const check = ins.options.url orelse return &.{};
        const args = argv orelse return &.{};
        assert(args.len > 0);
        var out: std.ArrayList(UrlCheck) = .empty;
        for (args[1..]) |arg| {
            const colon = std.mem.find(u8, arg, "://") orelse continue;
            if (colon == 0 or colon + 3 >= arg.len or !std.ascii.isAlphabetic(arg[0])) continue;
            const scheme = arg[0..colon];
            const valid = for (scheme) |c| {
                if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "+.-", c) == null) {
                    break false;
                }
            } else true;
            if (!valid) continue;
            try out.append(ins.arena, .{ .url = arg, .allowed = check(ins.options.context, arg) });
        }
        return out.items;
    }

    /// The files a command's redirections open, each with the grants' verdict.
    fn redirects(ins: *Inspector, cmd: *const Command) Error![]const PathCheck {
        assert(cmd.redirects.len <= max_len);
        const sh = ins.sh;
        var out: std.ArrayList(PathCheck) = .empty;
        for (cmd.redirects) |r| {
            const write = opens(r) orelse continue;
            const raw = r.target.raw;
            if (!try static(ins.arena, raw)) {
                try out.append(ins.arena, .{ .path = raw, .write = write, .allowed = null });
                continue;
            }
            const target = try expand.string(sh, ins.arena, &.{}, raw, .{});
            if (r.op == .dup_out and descriptor(target)) continue;
            if (device(target)) continue;
            if (target.len == 0 or (target[0] != '/' and ins.state.cwd == null)) {
                try out.append(ins.arena, .{ .path = target, .write = write, .allowed = null });
                continue;
            }
            const mark = sh.temp.end_index;
            defer sh.temp.end_index = mark;
            try ins.chdir(ins.state.cwd);
            const full = try ins.arena.dupe(u8, try sh.resolve(sh.alloc(), target));
            try out.append(ins.arena, .{
                .path = full,
                .write = write,
                .allowed = ins.permits(full, r.op),
            });
        }
        return out.items;
    }

    /// Whether the volume's grants let a redirection open `full`, as `Volume.apply` decides
    /// before any lookup. The shell reads /etc/passwd from its own copy.
    fn permits(ins: *const Inspector, full: Bytes, op: syntax.RedirectOp) bool {
        assert(full.len > 0);
        const tree = ins.real orelse return false;
        if (op == .read) return eql(full, "/etc/passwd") or
            if (tree.permits(ins.sh.access, .read, full)) |_| true else |_| false;
        const append = op == .append or op == .both_append;
        const kind: files.Operation = if (append) .append else .put;
        if (tree.permits(ins.sh.access, kind, full)) |_| {} else |_| return false;
        if (op != .read_write) return true;
        return if (tree.permits(ins.sh.access, .read, full)) |_| true else |_| false;
    }
};

/// Whether a redirection opens a file to write, to read, or none at all.
fn opens(r: syntax.Redirect) ?bool {
    assert(r.target.raw.len <= max_len);
    return switch (r.op) {
        .read => false,
        .write, .append, .clobber, .read_write, .both, .both_append => true,
        // `>&WORD` duplicates a descriptor unless WORD names a file.
        .dup_out => !descriptor(r.target.raw),
        .dup_in, .heredoc, .herestring => null,
    };
}

/// Whether a `>&` target names a descriptor, or `-` to close one.
fn descriptor(target: Bytes) bool {
    assert(target.len <= max_len);
    if (target.len == 0) return false;
    const digits = std.mem.trimEnd(u8, target, "-");
    if (digits.len == 0) return target.len == 1;
    for (digits) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// The devices the shell opens without the volume.
fn device(target: Bytes) bool {
    assert(target.len <= max_len);
    const names = [_]Bytes{
        "/dev/null",  "/dev/full",   "/dev/tty",
        "/dev/stdin", "/dev/stdout", "/dev/stderr",
    };
    for (names) |n| if (eql(target, n)) return true;
    return std.mem.startsWith(u8, target, "/dev/fd/");
}

/// The other command a command runs, which inspection does not resolve.
fn nests(name: Bytes, argv: ?[]const Bytes) ?Reason {
    assert(name.len <= max_len);
    if (eql(name, "eval") or eql(name, "source") or eql(name, ".")) return .eval;
    const base = name[(std.mem.findScalarLast(u8, name, '/') orelse 0)..];
    const shell = eql(base, "bash") or eql(base, "sh") or eql(base, "/bash") or eql(base, "/sh");
    if (shell or eql(name, "xargs")) return .nested;
    const args = (argv orelse return if (watched.has(name)) .nested else null)[1..];
    if (eql(name, "find")) {
        for (args) |a| if (eql(a, "-exec") or eql(a, "-execdir") or
            eql(a, "-ok") or eql(a, "-okdir"))
        {
            return .nested;
        };
        return null;
    }
    if (eql(name, "mapfile") or eql(name, "readarray") or eql(name, "compgen")) {
        for (args) |a| if (a.len > 1 and a[0] == '-' and std.mem.findAny(u8, a, "CF") != null) {
            return .nested;
        };
        return null;
    }
    if (eql(name, "trap")) {
        if (args.len < 2 or args[0].len == 0 or eql(args[0], "-") or args[0][0] == '-') return null;
        return .nested;
    }
    if (!watched.has(name) or args.len == 0) return null;
    for (args) |a| {
        if (a.len > 1 and a[0] == '-') {
            if (eql(name, "command") and std.mem.findAny(u8, a, "vV") != null) return null;
            continue;
        }
        return .nested;
    }
    return null;
}

/// The commands `nests` reads, which run another command named in their arguments.
const watched = std.StaticStringMap(void).initComptime(.{
    .{"command"}, .{"builtin"}, .{"exec"},    .{"trap"}, .{"env"},     .{"nice"},
    .{"nohup"},   .{"stdbuf"},  .{"timeout"}, .{"find"}, .{"mapfile"}, .{"readarray"},
    .{"compgen"},
});

/// Inspects `source` on `sh`, a shell that has not started, bound to the script's volume,
/// grants, environment and working directory. `probe` is an empty volume whose trace
/// refuses every request. The report and its slices live in `arena`.
pub fn run(
    sh: *Shell,
    probe: *files.Volume,
    arena: Allocator,
    source: Bytes,
    options: Options,
) Error!Report {
    assert(source.len <= max_len);
    assert(!sh.probe);
    const start = try arena.dupe(u8, sh.env.cwd);
    const own = sh.env.cwd;
    const phys = sh.env.phys;
    defer {
        sh.env.cwd = own;
        sh.env.phys = phys;
    }
    var ins: Inspector = .{
        .sh = sh,
        .arena = arena,
        .options = options,
        .real = sh.tree,
        .probe = probe,
        .start = start,
        .state = .{ .cwd = start, .cdpath = sh.scalar("CDPATH") != null },
    };
    var p = syntax.Parser.init(arena, source);
    var roots: std.ArrayList([]const Command) = .empty;
    var failure: ?Failure = null;
    for (0..source.len + 2) |_| {
        const cmds = p.next() catch |e| {
            if (e != error.Syntax) return e;
            const token = if (p.failure.eof) "end of file" else p.failure.token;
            failure = .{ .line = p.failure.line, .token = token };
            break;
        } orelse break;
        try roots.append(arena, cmds);
    }
    try ins.survey(roots.items);
    try ins.walk(roots.items);
    return .{ .complete = failure == null, .syntax = failure, .commands = ins.entries.items };
}
