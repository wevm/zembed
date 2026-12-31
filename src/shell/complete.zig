//! Programmable completion: the `compgen`, `complete` and `compopt` builtins, and the
//! `enable` builtin whose state `compgen -A enabled` reads. bash 5.3 Reference Manual,
//! section 8.6, "Programmable Completion", and bash's `builtins/complete.def`.
//!
//! The shell keeps completion specifications per command name, in the order `complete`
//! defined them. `compgen` generates matches from a specification's actions, glob, word
//! list, function and command, filters them by `-X`, and adds `-P` and `-S`. A function or
//! command runs as a script the shell pushes, which then calls `compgen` again with a
//! marker word to finish, since a builtin cannot wait for shell code.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const interp = @import("interp.zig");
const builtins = @import("builtins.zig");
const glob = @import("glob.zig");
const expand = @import("expand.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;

/// The actions in the order `complete -p` prints them: first those with a letter.
const actions = [_]struct { name: Bytes, letter: u8 }{
    .{ .name = "alias", .letter = 'a' },   .{ .name = "builtin", .letter = 'b' },
    .{ .name = "command", .letter = 'c' }, .{ .name = "directory", .letter = 'd' },
    .{ .name = "export", .letter = 'e' },  .{ .name = "file", .letter = 'f' },
    .{ .name = "group", .letter = 'g' },   .{ .name = "job", .letter = 'j' },
    .{ .name = "keyword", .letter = 'k' }, .{ .name = "service", .letter = 's' },
    .{ .name = "user", .letter = 'u' },    .{ .name = "variable", .letter = 'v' },
    .{ .name = "arrayvar", .letter = 0 },  .{ .name = "binding", .letter = 0 },
    .{ .name = "disabled", .letter = 0 },  .{ .name = "enabled", .letter = 0 },
    .{ .name = "function", .letter = 0 },  .{ .name = "helptopic", .letter = 0 },
    .{ .name = "hostname", .letter = 0 },  .{ .name = "running", .letter = 0 },
    .{ .name = "setopt", .letter = 0 },    .{ .name = "shopt", .letter = 0 },
    .{ .name = "signal", .letter = 0 },    .{ .name = "stopped", .letter = 0 },
};

/// The `-o` options in the order `complete -p` prints them.
const option_names = [_]Bytes{
    "bashdefault", "default",  "dirnames", "filenames", "fullquote", "noquote", "nosort",
    "nospace",     "plusdirs",
};

/// Every bash builtin, sorted by name.
pub const builtin_names = [_]Bytes{
    ".",         ":",        "[",       "alias",   "bg",      "bind",     "break",
    "builtin",   "caller",   "cd",      "command", "compgen", "complete", "compopt",
    "continue",  "declare",  "dirs",    "disown",  "echo",    "enable",   "eval",
    "exec",      "exit",     "export",  "false",   "fc",      "fg",       "getopts",
    "hash",      "help",     "history", "jobs",    "kill",    "let",      "local",
    "logout",    "mapfile",  "popd",    "printf",  "pushd",   "pwd",      "read",
    "readarray", "readonly", "return",  "set",     "shift",   "shopt",    "source",
    "suspend",   "test",     "times",   "trap",    "true",    "type",     "typeset",
    "ulimit",    "umask",    "unalias", "unset",   "wait",
};

/// The topics `help` knows, which `compgen -A helptopic` lists: builtins and keywords.
const help_topics = [_]Bytes{
    "!",         "%",         "(( ... ))", ".",       ":",         "[",
    "[[ ... ]]", "alias",     "bg",        "bind",    "break",     "builtin",
    "caller",    "case",      "cd",        "command", "compgen",   "complete",
    "compopt",   "continue",  "coproc",    "declare", "dirs",      "disown",
    "echo",      "enable",    "eval",      "exec",    "exit",      "export",
    "false",     "fc",        "fg",        "for",     "for ((",    "function",
    "getopts",   "hash",      "help",      "history", "if",        "jobs",
    "kill",      "let",       "local",     "logout",  "mapfile",   "popd",
    "printf",    "pushd",     "pwd",       "read",    "readarray", "readonly",
    "return",    "select",    "set",       "shift",   "shopt",     "source",
    "suspend",   "test",      "time",      "times",   "trap",      "true",
    "type",      "typeset",   "ulimit",    "umask",   "unalias",   "unset",
    "until",     "variables", "wait",      "while",   "{ ... }",
};

/// The order bash's gen_action_completions generates the actions in.
const generation_order = [_]Bytes{
    "alias",    "arrayvar",  "binding",   "builtin",  "disabled", "enabled", "export",
    "function", "helptopic", "hostname",  "job",      "keyword",  "running", "setopt",
    "shopt",    "signal",    "stopped",   "variable", "command",  "file",    "user",
    "group",    "service",   "directory",
};

/// The readline commands `compgen -A binding` lists.
const bindings = [_]Bytes{
    "abort",                  "accept-line",        "backward-char",   "backward-delete-char",
    "backward-kill-line",     "backward-kill-word", "backward-word",   "beginning-of-history",
    "beginning-of-line",      "complete",           "delete-char",     "end-of-history",
    "end-of-line",            "forward-char",       "forward-word",    "history-search-backward",
    "history-search-forward", "kill-line",          "kill-word",       "next-history",
    "previous-history",       "tab-insert",         "transpose-chars", "undo",
    "unix-line-discard",      "unix-word-rubout",   "yank",
};

/// One completion specification, as `complete` stores it.
pub const Spec = struct {
    actions: u32 = 0,
    options: u16 = 0,
    glob: ?Bytes = null,
    words: ?Bytes = null,
    prefix: ?Bytes = null,
    suffix: ?Bytes = null,
    filter: ?Bytes = null,
    command: ?Bytes = null,
    function: ?Bytes = null,
    /// The array `compgen -V` stores the matches in instead of printing them.
    array: ?Bytes = null,
};

/// Completion state: the specifications by name and the disabled builtins.
pub const State = struct {
    names: std.ArrayList(Bytes) = .empty,
    specs: std.ArrayList(Spec) = .empty,
    disabled: std.ArrayList([]u8) = .empty,
    /// Holds names and option values for the shell's life. It starts at the first spec.
    arena: ?std.heap.ArenaAllocator = null,

    pub fn deinit(state: *State, gpa: Allocator) void {
        assert(state.names.items.len <= max_len);
        assert(state.specs.items.len <= max_len);
        if (state.arena) |*held| held.deinit();
        for (state.disabled.items) |d| gpa.free(d);
        state.names.deinit(gpa);
        state.specs.deinit(gpa);
        state.disabled.deinit(gpa);
        state.* = .{};
    }
};

fn actionIndex(name: Bytes) ?u5 {
    assert(name.len <= max_len);
    assert(actions.len <= 32);
    for (actions, 0..) |act, k| if (std.mem.eql(u8, act.name, name)) return @intCast(k);
    return null;
}

fn letterIndex(c: u8) ?u5 {
    assert(actions.len <= 32);
    assert(c != 0);
    for (actions, 0..) |act, k| if (act.letter == c) return @intCast(k);
    return null;
}

fn optionIndex(name: Bytes) ?u4 {
    assert(name.len <= max_len);
    assert(option_names.len <= 16);
    for (option_names, 0..) |o, k| if (std.mem.eql(u8, o, name)) return @intCast(k);
    return null;
}

/// What a `complete` or `compgen` command line holds besides its specification.
const Parsed = struct {
    spec: Spec = .{},
    print: bool = false,
    remove: bool = false,
    special: u8 = 0,
    rest: []const Bytes = &.{},
    status: ?u8 = null,
    /// Whether any option came, without which `compgen` succeeds at once.
    given: bool = false,
};

fn usage(sh: *Shell, name: Bytes) void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    if (std.mem.eql(u8, name, "compgen")) {
        sh.usage("compgen: usage: compgen [-V varname] [-abcdefgjksuv] [-o option] " ++
            "[-A action] " ++
            "[-G globpat] [-W wordlist] [-F function] [-C command] [-X filterpat] " ++
            "[-P prefix] [-S suffix] [word]", .{});
    } else sh.usage("complete: usage: complete [-abcdefgjksuv] [-pr] [-DEI] [-o option] " ++
        "[-A action] [-G globpat] [-W wordlist] [-F function] [-C command] [-X filterpat] " ++
        "[-P prefix] [-S suffix] [name ...]", .{});
}

/// `c` is any byte of a script's word, so `--x` asks about a dash.
fn takesArg(c: u8) bool {
    assert(c != 0);
    return std.mem.findScalar(u8, "oAGWFCXPSV", c) != null;
}

fn parse(sh: *Shell, name: Bytes, argv: []const Bytes) Error!Parsed {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var p: Parsed = .{};
    var i: u32 = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--")) {
            i += 1;
            break;
        }
        // Only `compopt` reads `+o`. Here bash takes a word with a plus as a name.
        if (arg.len < 2 or arg[0] != '-') break;
        p.given = true;
        var k: u32 = 1;
        while (k < arg.len) : (k += 1) {
            const c = arg[k];
            if (!takesArg(c)) {
                if (!flag(&p, c, name)) return badOption(sh, name, c);
                continue;
            }
            const value = if (k + 1 < arg.len) arg[k + 1 ..] else blk: {
                i += 1;
                if (i >= argv.len) {
                    sh.report("{s}: -{c}: option requires an argument", .{ name, c });
                    usage(sh, name);
                    return .{ .status = 2 };
                }
                break :blk argv[i];
            };
            k = @intCast(arg.len);
            if (try argOption(sh, name, &p.spec, c, value)) |s| {
                return .{ .status = s };
            }
        }
    }
    p.rest = argv[@min(i, argv.len)..];
    return p;
}

fn badOption(sh: *Shell, name: Bytes, c: u8) Parsed {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    sh.report("{s}: -{c}: invalid option", .{ name, c });
    usage(sh, name);
    return .{ .status = 2 };
}

fn flag(p: *Parsed, c: u8, name: Bytes) bool {
    assert(name.len <= max_len);
    assert(c != 0);
    const is_complete = std.mem.eql(u8, name, "complete");
    switch (c) {
        'p' => p.print = is_complete,
        'r' => p.remove = is_complete,
        'D', 'E', 'I' => p.special = firstSpecial(p.special, c),
        else => {
            const k = letterIndex(c) orelse return false;
            p.spec.actions |= @as(u32, 1) << k;
            return true;
        },
    }
    return is_complete;
}

fn argOption(sh: *Shell, name: Bytes, spec: *Spec, c: u8, value: Bytes) Error!?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    switch (c) {
        'o' => {
            const k = optionIndex(value) orelse {
                sh.report("{s}: {s}: invalid option name", .{ name, value });
                return 2;
            };
            spec.options |= @as(u16, 1) << k;
        },
        'A' => {
            const k = actionIndex(value) orelse {
                sh.report("{s}: {s}: invalid action name", .{ name, value });
                return 2;
            };
            spec.actions |= @as(u32, 1) << k;
        },
        'G' => spec.glob = value,
        'W' => spec.words = value,
        'F' => {
            // bash's build_actions rejects a name with a character that breaks words.
            if (std.mem.findAny(u8, value, "()<>;&| \t\n") != null) {
                sh.report("{s}: `{s}': not a valid identifier", .{ name, value });
                return 2;
            }
            spec.function = value;
        },
        'C' => spec.command = value,
        'X' => spec.filter = value,
        'P' => spec.prefix = value,
        'S' => spec.suffix = value,
        'V' => {
            if (!std.mem.eql(u8, name, "compgen")) return badOption(sh, name, c).status;
            spec.array = value;
        },
        else => unreachable,
    }
    return null;
}

/// The one of `-D`, `-E` and `-I` that wins when several come: bash checks them in that
/// order.
fn firstSpecial(old: u8, c: u8) u8 {
    assert(std.mem.findScalar(u8, "DEI", c) != null);
    assert(old == 0 or std.mem.findScalar(u8, "DEI", old) != null);
    if (old == 0) return c;
    return @min(old, c);
}

fn specialName(c: u8) Bytes {
    assert(c != 0);
    assert(std.mem.findScalar(u8, "DEI", c) != null);
    return switch (c) {
        'D' => "_DefaultCmD_",
        'E' => "_EmptycmD_",
        'I' => "_InitialWorD_",
        else => unreachable,
    };
}

fn find(sh: *Shell, name: Bytes) ?u32 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    for (sh.completion.names.items, 0..) |n, k| if (std.mem.eql(u8, n, name)) return @intCast(k);
    return null;
}

/// The `complete` builtin.
pub fn complete(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    const p = try parse(sh, "complete", argv);
    if (p.status) |s| return s;
    const names: []const Bytes = if (p.special != 0) &.{specialName(p.special)} else p.rest;
    // As bash's complete_builtin: -p wins, then -r, and no option and no name prints all.
    if (p.print or (names.len == 0 and !p.given)) return try printSpecs(sh, names);
    if (p.remove) return try remove(sh, names);
    if (names.len == 0) {
        usage(sh, "complete");
        return 2;
    }
    const a = arena(sh);
    var spec = p.spec;
    inline for (.{ "glob", "words", "prefix", "suffix", "filter", "command", "function" }) |f| {
        if (@field(spec, f)) |v| @field(spec, f) = try a.dupe(u8, v);
    }
    for (names) |name| {
        if (find(sh, name)) |k| {
            sh.completion.specs.items[k] = spec;
            continue;
        }
        try sh.completion.names.append(sh.gpa, try a.dupe(u8, name));
        assert(sh.completion.names.items.len > 0);
        try sh.completion.specs.append(sh.gpa, spec);
    }
    return 0;
}

fn arena(sh: *Shell) Allocator {
    assert(sh.frames.items.len <= interp.max_frames);
    const state = &sh.completion;
    if (state.arena == null) state.arena = .init(sh.gpa);
    assert(state.arena != null);
    return state.arena.?.allocator();
}

fn remove(sh: *Shell, names: []const Bytes) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    if (names.len == 0) {
        sh.completion.names.clearRetainingCapacity();
        assert(sh.completion.names.items.len == 0);
        sh.completion.specs.clearRetainingCapacity();
        return 0;
    }
    var status: u8 = 0;
    for (names) |name| {
        // bash's progcomp_remove succeeds while no specification was ever defined.
        if (sh.completion.arena == null) continue;
        const k = find(sh, name) orelse {
            sh.report("complete: {s}: no completion specification", .{name});
            status = 1;
            continue;
        };
        _ = sh.completion.names.orderedRemove(k);
        _ = sh.completion.specs.orderedRemove(k);
    }
    return status;
}

fn printSpecs(sh: *Shell, names: []const Bytes) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var status: u8 = 0;
    if (names.len == 0) {
        for (sh.completion.names.items, sh.completion.specs.items) |n, spec| {
            try printSpec(sh, n, spec);
        }
        return 0;
    }
    for (names) |raw| {
        const name = if (raw.len == 2 and raw[0] == '-' and
            std.mem.findScalar(u8, "DEI", raw[1]) != null) specialName(raw[1]) else raw;
        const k = find(sh, name) orelse {
            sh.report("complete: {s}: no completion specification", .{name});
            status = 1;
            continue;
        };
        try printSpec(sh, name, sh.completion.specs.items[k]);
    }
    return status;
}

fn printSpec(sh: *Shell, name: Bytes, spec: Spec) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const a = sh.alloc();
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "complete ");
    for (option_names, 0..) |o, k| {
        if (spec.options & (@as(u16, 1) << @intCast(k)) != 0) try out.print(a, "-o {s} ", .{o});
    }
    for (actions, 0..) |act, k| {
        if (spec.actions & (@as(u32, 1) << @intCast(k)) == 0) continue;
        if (act.letter != 0) try out.print(a, "-{c} ", .{act.letter});
    }
    for (actions, 0..) |act, k| {
        if (spec.actions & (@as(u32, 1) << @intCast(k)) == 0) continue;
        if (act.letter == 0) try out.print(a, "-A {s} ", .{act.name});
    }
    const quoted = [_]struct { v: ?Bytes, f: u8 }{
        .{ .v = spec.glob, .f = 'G' },   .{ .v = spec.words, .f = 'W' },
        .{ .v = spec.prefix, .f = 'P' }, .{ .v = spec.suffix, .f = 'S' },
        .{ .v = spec.filter, .f = 'X' }, .{ .v = spec.command, .f = 'C' },
    };
    for (quoted) |q| if (q.v) |v| try out.print(a, "-{c} {s} ", .{ q.f, try single(a, v) });
    if (spec.function) |f| try out.print(a, "-F {s} ", .{try metaQuoted(a, f)});
    try out.print(a, "{s}\n", .{try shownName(a, name)});
    try sh.write(1, out.items);
}

/// A specification's name as bash's print_cmd_name prints it: `-D`, `-E` or `-I` for the
/// special ones, and quoted when it holds a shell metacharacter.
fn shownName(a: Allocator, name: Bytes) Error!Bytes {
    assert(name.len <= max_len);
    const special = [_][2]Bytes{
        .{ "_DefaultCmD_", "-D" }, .{ "_EmptycmD_", "-E" }, .{ "_InitialWorD_", "-I" },
    };
    for (special) |p| if (std.mem.eql(u8, name, p[0])) return p[1];
    if (name.len == 0) return "''";
    assert(name.len > 0);
    return metaQuoted(a, name);
}

/// Quotes `s` when it holds a shell metacharacter, as bash's sh_contains_shell_metas finds
/// one: a `~` counts at the start or after `=` or `:`, and a `#` only at the start.
fn metaQuoted(a: Allocator, s: Bytes) Error!Bytes {
    assert(s.len <= max_len);
    const metas = " \t\n'\"\\|&;()<>!{}*[?]^$`";
    for (s, 0..) |c, k| {
        const prev: u8 = if (k > 0) s[k - 1] else 0;
        const tilde = c == '~' and (k == 0 or prev == '=' or prev == ':');
        const hash = c == '#' and k == 0;
        if (tilde or hash or std.mem.findScalar(u8, metas, c) != null) return single(a, s);
    }
    assert(metas.len > 0);
    return s;
}

fn single(a: Allocator, s: Bytes) Error!Bytes {
    assert(s.len <= max_len);
    var o: std.ArrayList(u8) = .empty;
    try o.append(a, '\'');
    for (s) |c| if (c == '\'') try o.appendSlice(a, "'\\''") else try o.append(a, c);
    try o.append(a, '\'');
    assert(o.items.len >= 2);
    return o.items;
}

/// The `compopt` builtin. Outside a completion function it changes named specifications.
pub fn compopt(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    var on: u16 = 0;
    var off: u16 = 0;
    var i: u32 = 1;
    var special: u8 = 0;
    while (i < argv.len and argv[i].len > 1 and (argv[i][0] == '-' or argv[i][0] == '+')) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--")) {
            i += 1;
            break;
        }
        if (arg[1] == 'D' or arg[1] == 'E' or arg[1] == 'I') {
            special = firstSpecial(special, arg[1]);
            i += 1;
            continue;
        }
        const attached = arg.len > 2;
        if (arg[1] != 'o' or (!attached and i + 1 >= argv.len)) {
            sh.report("compopt: {s}: invalid option", .{arg[0..2]});
            sh.usage("compopt: usage: compopt [-o|+o option] [-DEI] [name ...]", .{});
            return 2;
        }
        const value = if (attached) arg[2..] else argv[i + 1];
        const k = optionIndex(value) orelse {
            sh.report("compopt: {s}: invalid option name", .{value});
            return 2;
        };
        // Both sets keep each bit, and `+o` wins, as bash's compopt_builtin applies them.
        const bit = @as(u16, 1) << k;
        if (arg[0] == '-') on |= bit else off |= bit;
        i += if (attached) 1 else 2;
    }
    const names: []const Bytes = if (special != 0) &.{specialName(special)} else argv[i..];
    if (names.len == 0) {
        sh.report("compopt: not currently executing completion function", .{});
        return 1;
    }
    var status: u8 = 0;
    for (names) |name| {
        const k = find(sh, name) orelse {
            sh.report("compopt: {s}: no completion specification", .{name});
            status = 1;
            continue;
        };
        const spec = &sh.completion.specs.items[k];
        if (on == 0 and off == 0) {
            try printOptions(sh, name, spec.options);
            continue;
        }
        spec.options = (spec.options | on) & ~off;
    }
    return status;
}

/// Prints every option of a specification as `compopt` with no option does: `-o` for each
/// one set and `+o` for each one clear, then the name.
fn printOptions(sh: *Shell, name: Bytes, options: u16) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(name.len > 0);
    const a = sh.alloc();
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "compopt ");
    for (option_names, 0..) |o, k| {
        const set = options & (@as(u16, 1) << @intCast(k)) != 0;
        try out.print(a, "{s} {s} ", .{ if (set) "-o" else "+o", o });
    }
    try out.print(a, "{s}\n", .{try shownName(a, name)});
    try sh.write(1, out.items);
}

/// The `compgen` builtin: prints the matches of a specification for one word.
/// The first word of the call that finishes a `compgen` whose function or command ran.
const finish_marker = "\x01";
/// The variable that holds a `-C` command's output until `compgen` finishes.
const command_output = "__zembed_compgen";
const comp_vars = [_]Bytes{
    "COMP_LINE", "COMP_POINT", "COMP_KEY", "COMP_TYPE", "COMP_CWORD", "COMP_WORDS",
};

pub fn compgen(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    const finishing = argv.len > 1 and std.mem.startsWith(u8, argv[1], finish_marker);
    const args = if (finishing) argv[1..] else argv;
    const p = try parse(sh, "compgen", args);
    if (p.status) |s| return s;
    // bash's build_actions fails without an option, and compgen then succeeds.
    if (!p.given) return 0;
    const word = if (p.rest.len > 0) p.rest[0] else "";
    const runs = p.spec.function != null or p.spec.command != null;
    if (runs and !finishing) {
        try pushRuns(sh, p.spec, args, word);
        return null;
    }
    // The marker carries the function's status, and 124 asks to restart, which compgen
    // ignores along with the function's matches.
    const restart = finishing and std.mem.eql(u8, argv[1][1..], "124");
    const ran = if (finishing) try collected(sh, p.spec, restart) else &.{};
    const matches = try generate(sh, p.spec, word, ran);
    const a = sh.alloc();
    var all: std.ArrayList(Bytes) = .empty;
    for (matches.main) |m| {
        const pre = p.spec.prefix orelse "";
        const suf = p.spec.suffix orelse "";
        try all.append(a, try a.print("{s}{s}{s}", .{ pre, m, suf }));
    }
    try all.appendSlice(a, matches.extra);
    if (p.spec.array) |name| {
        const v = try sh.env.vars.ensure(sh.target(name));
        try sh.env.vars.clearArray(v);
        for (all.items, 0..) |m, k| try sh.env.vars.setIndex(v, @intCast(k), m);
    } else for (all.items) |m| try sh.write(1, try a.print("{s}\n", .{m}));
    return if (all.items.len == 0) 1 else 0;
}

/// The matches of a specification: those `-P` and `-S` decorate, then the directories and
/// files that `-o plusdirs`, `-o dirnames` and `-o default` add.
const Matches = struct { main: []const Bytes, extra: []const Bytes };

/// Pushes the script that runs a `-F` function and a `-C` command with the empty line
/// `compgen` completes, then finishes `compgen` with the same options.
fn pushRuns(sh: *Shell, spec: Spec, args: []const Bytes, word: Bytes) Error!void {
    assert(args.len > 0);
    assert(spec.function != null or spec.command != null);
    const a = sh.alloc();
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(a, "COMP_LINE= COMP_POINT=0 COMP_KEY=0 COMP_TYPE=0 COMP_CWORD=-1 " ++
        "COMP_WORDS=()\n");
    const call = try a.print(" compgen {s} ''", .{try expand.quote(a, word)});
    if (spec.function != null) {
        sh.report("compgen: warning: -F option may not work as you expect", .{});
    }
    if (spec.command) |c| {
        sh.report("compgen: warning: -C option may not work as you expect", .{});
        try s.print(a, command_output ++ "=$({s}{s})\n", .{ c, call });
    }
    // The function runs last, so the finishing call reads its status from $?.
    if (spec.function) |f| try s.print(a, "{s}{s}\n", .{ try expand.quote(a, f), call });
    try s.appendSlice(a, "compgen $'\\001'$?");
    for (args[1..]) |arg| try s.print(a, " {s}", .{try expand.quote(a, arg)});
    try s.append(a, '\n');
    assert(s.items.len > 0);
    try sh.pushProgram(s.items, .eval);
}

/// The matches a function left in COMPREPLY and a command printed, one per line. Removes
/// the COMP_ variables and the command's output.
fn collected(sh: *Shell, spec: Spec, restart: bool) Error![]const Bytes {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const a = sh.alloc();
    var out: std.ArrayList(Bytes) = .empty;
    if (spec.function != null and !restart) {
        const v = try sh.lookupVar(a, "COMPREPLY", "@");
        for (v.list) |item| try out.append(a, item);
    }
    if (spec.command != null) {
        const text = try a.dupe(u8, sh.scalar(command_output) orelse "");
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| if (line.len > 0) try out.append(a, line);
    }
    for (comp_vars ++ [_]Bytes{command_output}) |name| {
        if (sh.env.vars.get(name)) |v| if (!v.attrs.readonly) sh.env.vars.remove(name);
    }
    assert(out.items.len <= max_len);
    return out.items;
}

fn generate(sh: *Shell, spec: Spec, word: Bytes, ran: []const Bytes) Error!Matches {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const a = sh.alloc();
    var out: std.ArrayList(Bytes) = .empty;
    for (generation_order) |act| {
        const k = actionIndex(act).?;
        if (spec.actions & (@as(u32, 1) << k) == 0) continue;
        const items = try actionItems(sh, act, word);
        for (items) |item| if (std.mem.startsWith(u8, item, word)) try out.append(a, item);
    }
    const o = spec.options;
    const dirnames = o & (1 << 2) != 0;
    const plusdirs = o & (1 << 8) != 0;
    const default = o & (1 << 1) != 0;
    if (spec.glob) |g| try globItems(sh, g, &out);
    if (spec.words) |w| try wordItems(sh, w, word, &out);
    try out.appendSlice(a, ran);
    if (spec.filter) |f| try filter(sh, &out, f, word);
    var extra: std.ArrayList(Bytes) = .empty;
    if (plusdirs or (dirnames and out.items.len == 0)) {
        for (try files(sh, word, true)) |d| try extra.append(a, d);
    }
    if (default and out.items.len + extra.items.len == 0) {
        for (try files(sh, word, false)) |d| try extra.append(a, d);
    }
    return .{ .main = out.items, .extra = extra.items };
}

/// Adds the words of a `-W` list that start with the word: split at IFS first, then each
/// piece expanded, as bash's `split_at_delims` and `expand_words_shellexp` do.
fn wordItems(sh: *Shell, list: Bytes, word: Bytes, out: *std.ArrayList(Bytes)) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    // The words split at IFS but expand no pathnames, as bash's expand_words_shellexp.
    const noglob = sh.env.options.noglob;
    sh.env.options.noglob = true;
    defer sh.env.options.noglob = noglob;
    for (try splitWords(a, list, sh.ifs())) |piece| {
        for (try expand.braces(a, try plainDollars(a, piece))) |b| {
            const subs = try sh.runtimeSubs(a, b, false);
            for (try expand.fields(sh, a, subs, &.{.{ .raw = b, .line = sh.line }})) |item| {
                if (std.mem.startsWith(u8, item, word)) try out.append(a, item);
            }
        }
    }
    assert(out.items.len <= std.math.maxInt(u32));
}

/// Escapes each unquoted `$` before a quote, since the words of a `-W` list expand without
/// the parser that reads `$'...'` and `$"..."`, so bash keeps that `$` as text.
fn plainDollars(a: Allocator, word: Bytes) Error!Bytes {
    assert(word.len <= max_len);
    if (std.mem.findScalar(u8, word, '$') == null) return word;
    var out: std.ArrayList(u8) = .empty;
    var quote: u8 = 0;
    var depth: u32 = 0;
    var tick = false;
    var i: u32 = 0;
    while (i < word.len) : (i += 1) {
        const c = word[i];
        const next: u8 = if (i + 1 < word.len) word[i + 1] else 0;
        if (c == '\\' and quote != '\'' and next != 0) {
            try out.appendSlice(a, word[i .. i + 2]);
            i += 1;
            continue;
        }
        if (quote == 0 and c == '$' and next == '$') {
            try out.appendSlice(a, "$$");
            i += 1;
            continue;
        }
        // A substitution's own parser reads its `$'...'`, so its text stays as it is.
        if (quote == 0 and c == '`') tick = !tick;
        if (quote == 0 and c == '$' and next == '(') depth += 1;
        if (quote == 0 and c == ')' and depth > 0) depth -= 1;
        const plain = quote == 0 and depth == 0 and !tick;
        if (plain and c == '$' and (next == '\'' or next == '"')) try out.append(a, '\\');
        if (depth == 0 and !tick and (c == '\'' or c == '"')) {
            if (quote == 0) quote = c else if (quote == c) quote = 0;
        }
        try out.append(a, c);
    }
    assert(out.items.len >= word.len);
    return out.items;
}

/// Splits a `-W` word list at IFS characters outside quotes and substitutions, as bash's
/// split_at_delims does. A quote left open runs to the end and closes there, a substitution
/// left open stays open for its expansion to refuse, and a backslash left at the end
/// outside single quotes is dropped.
fn splitWords(a: Allocator, list: Bytes, ifs: Bytes) Error![]const Bytes {
    assert(list.len <= max_len);
    assert(ifs.len <= max_len);
    var words: std.ArrayList(Bytes) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var quote: u8 = 0;
    var depth: u32 = 0;
    var i: u32 = 0;
    while (i < list.len) : (i += 1) {
        const c = list[i];
        const open = quote != 0 or depth > 0;
        if (!open and std.mem.findScalar(u8, ifs, c) != null) {
            if (cur.items.len > 0) try words.append(a, try cur.toOwnedSlice(a));
            continue;
        }
        if (c == '\\' and quote != '\'') {
            if (i + 1 >= list.len) break;
            try cur.appendSlice(a, list[i .. i + 2]);
            i += 1;
            continue;
        }
        try cur.append(a, c);
        if (quote != 0) {
            if (c == quote) quote = 0;
        } else if (c == '\'' or c == '"' or c == '`') {
            quote = c;
        } else if (c == '$' and i + 1 < list.len and list[i + 1] == '(') {
            depth += 1;
            try cur.append(a, '(');
            i += 1;
        } else if (c == ')' and depth > 0) depth -= 1;
    }
    if (quote != 0) try cur.append(a, quote);
    if (cur.items.len > 0) try words.append(a, cur.items);
    return words.items;
}

fn filter(sh: *Shell, out: *std.ArrayList(Bytes), raw: Bytes, word: Bytes) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    const ext = sh.env.options.extglob and raw.len > 1 and raw[1] == '(';
    const negate = raw.len > 0 and raw[0] == '!' and !ext;
    const body = if (negate) raw[1..] else raw;
    var built: std.ArrayList(u8) = .empty;
    var i: u32 = 0;
    while (i < body.len) : (i += 1) {
        if (body[i] == '\\' and i + 1 < body.len) {
            try built.appendSlice(a, body[i .. i + 2]);
            i += 1;
        } else if (body[i] == '&') {
            try built.appendSlice(a, word);
            assert(built.items.len >= word.len);
        } else try built.append(a, body[i]);
    }
    const text = built.items;
    const pattern = try glob.compile(a, text, null, sh.env.options.extglob);
    var k: u32 = 0;
    while (k < out.items.len) {
        const hit = try glob.matches(a, pattern, out.items[k], false);
        if (hit != negate) _ = out.orderedRemove(k) else k += 1;
    }
    assert(k == out.items.len);
}

fn globItems(sh: *Shell, pattern_text: Bytes, out: *std.ArrayList(Bytes)) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const a = sh.alloc();
    const pattern = try glob.compile(a, pattern_text, null, sh.env.options.extglob);
    const names = try sh.listDir(a, ".");
    for (names) |n| {
        if (n[0] == '.' and pattern_text.len > 0 and pattern_text[0] != '.') continue;
        if (try glob.matches(a, pattern, n, false)) try out.append(a, n);
    }
}

fn lessThan(_: void, x: Bytes, y: Bytes) bool {
    assert(x.len <= max_len);
    assert(y.len <= max_len);
    return std.mem.lessThan(u8, x, y);
}

fn sorted(list: []Bytes) []const Bytes {
    assert(list.len <= max_len);
    std.mem.sort(Bytes, list, {}, lessThan);
    assert(list.len <= max_len);
    return list;
}

/// The files that complete a word, or only its directories.
fn files(sh: *Shell, word: Bytes, dirs_only: bool) Error![]const Bytes {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const a = sh.alloc();
    const slash = std.mem.findScalarLast(u8, word, '/');
    const dir = if (slash) |s| (if (s == 0) "/" else word[0..s]) else ".";
    const head = if (slash) |s| word[0 .. s + 1] else "";
    const base = if (slash) |s| word[s + 1 ..] else word;
    var out: std.ArrayList(Bytes) = .empty;
    // bash expands a tilde and variables in the directory it lists, and shows the word as
    // typed (bashline.c, bash_directory_completion_hook).
    const real = try expandDir(sh, dir);
    if (slash != null and !sh.isDir(a, real)) return out.items;
    for (try sh.listDir(a, real)) |n| {
        if (!std.mem.startsWith(u8, n, base)) continue;
        const path = try std.mem.concat(a, u8, &.{ head, n });
        const sep: Bytes = if (std.mem.endsWith(u8, real, "/")) "" else "/";
        if (dirs_only and !sh.isDir(a, try std.mem.concat(a, u8, &.{ real, sep, n }))) continue;
        try out.append(a, path);
        assert(out.items.len > 0);
    }
    return sorted(out.items);
}

/// Returns `dir` with a leading `~` and its variables expanded.
fn expandDir(sh: *Shell, dir: Bytes) Error!Bytes {
    assert(dir.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    const tilde = dir[0] == '~' and (dir.len == 1 or dir[1] == '/');
    const home = if (tilde) sh.scalar("HOME") orelse "" else "";
    const rest = if (tilde) dir[1..] else dir;
    if (std.mem.findScalar(u8, rest, '$') == null) return std.mem.concat(a, u8, &.{ home, rest });
    const expanded = expand.string(sh, a, &.{}, rest, .{}) catch return dir;
    return std.mem.concat(a, u8, &.{ home, expanded });
}

fn actionItems(sh: *Shell, name: Bytes, word: Bytes) Error![]const Bytes {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const a = sh.alloc();
    var out: std.ArrayList(Bytes) = .empty;
    const eql = std.mem.eql;
    if (eql(u8, name, "alias")) {
        var it = sh.env.aliases.keyIterator();
        while (it.next()) |k| try out.append(a, k.*);
    } else if (eql(u8, name, "builtin") or eql(u8, name, "enabled")) {
        for (builtin_names) |b| if (!disabled(sh, b)) try out.append(a, b);
    } else if (eql(u8, name, "disabled")) {
        for (builtin_names) |b| if (disabled(sh, b)) try out.append(a, b);
    } else if (eql(u8, name, "function")) {
        var it = sh.env.functions.keyIterator();
        while (it.next()) |k| try out.append(a, k.*);
    } else if (eql(u8, name, "variable") or eql(u8, name, "export") or
        eql(u8, name, "arrayvar"))
    {
        try variables(sh, name, &out);
    } else if (eql(u8, name, "keyword")) {
        return &builtins.keyword_names;
    } else if (eql(u8, name, "setopt")) {
        return &builtins.set_options;
    } else if (eql(u8, name, "shopt")) {
        return &builtins.shopt_names;
    } else if (eql(u8, name, "signal")) {
        try out.append(a, "EXIT");
        for (1..65) |k| {
            if (k == 32 or k == 33) continue;
            try out.append(a, try builtins.signalName(a, @intCast(k)));
            assert(out.items.len > 0);
        }
        try out.appendSlice(a, &.{ "DEBUG", "ERR", "RETURN" });
        return out.items;
    } else if (eql(u8, name, "binding")) {
        return &bindings;
    } else if (eql(u8, name, "helptopic")) {
        return &help_topics;
    } else if (eql(u8, name, "file") or eql(u8, name, "directory")) {
        return files(sh, word, eql(u8, name, "directory"));
    } else if (eql(u8, name, "command")) {
        try commands(sh, word, &out);
        return out.items;
    } else if (eql(u8, name, "user")) {
        // getpwent reads the users in the file's order, which bash keeps.
        var lines = std.mem.tokenizeScalar(u8, interp.etc_passwd, '\n');
        while (lines.next()) |line| try out.append(a, line[0..std.mem.findScalar(u8, line, ':').?]);
        return out.items;
    }
    return sorted(out.items);
}

fn variables(sh: *Shell, action: Bytes, out: *std.ArrayList(Bytes)) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const a = sh.alloc();
    var it = sh.env.vars.map.iterator();
    while (it.next()) |e| {
        const v = e.value_ptr;
        if (v.attrs.unset and v.value == .scalar) continue;
        if (std.mem.eql(u8, action, "export") and !v.attrs.exported) continue;
        if (std.mem.eql(u8, action, "arrayvar") and v.value == .scalar) continue;
        try out.append(a, e.key_ptr.*);
    }
}

fn commands(sh: *Shell, word: Bytes, out: *std.ArrayList(Bytes)) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const a = sh.alloc();
    var names: std.ArrayList(Bytes) = .empty;
    var al = sh.env.aliases.keyIterator();
    while (al.next()) |k| try names.append(a, k.*);
    try out.appendSlice(a, sorted(names.items));
    for (builtin_names) |b| if (!disabled(sh, b)) try out.append(a, b);
    names = .empty;
    var fit = sh.env.functions.keyIterator();
    while (fit.next()) |k| try names.append(a, k.*);
    try out.appendSlice(a, sorted(names.items));
    for (builtins.keyword_names) |k| try out.append(a, k);
    if (std.mem.findScalar(u8, word, '/') != null) {
        for (try files(sh, word, false)) |f| try out.append(a, f);
        return;
    }
    const path = sh.scalar("PATH") orelse "";
    var it = std.mem.splitScalar(u8, path, ':');
    for (0..path.len + 1) |_| {
        const dir = it.next() orelse break;
        if (dir.len == 0) continue;
        if (std.mem.eql(u8, dir, "/usr/bin") or std.mem.eql(u8, dir, "/bin")) {
            var provided: std.ArrayList(Bytes) = .empty;
            try builtins.providedNames(a, &provided);
            for (provided.items) |n| if (sh.provides(n)) try out.append(a, n);
            continue;
        }
        // bash lists the executable files a PATH directory holds, after following links.
        for (try sh.listDir(a, dir)) |n| {
            const full = try a.print("{s}/{s}", .{ dir, n });
            const st = sh.stat(a, full) orelse continue;
            if (st.whole or st.meta.mode & 0o111 == 0) continue;
            try out.append(a, n);
        }
    }
}

/// Whether `enable -n` turned a builtin off.
pub fn disabled(sh: *Shell, name: Bytes) bool {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    for (sh.completion.disabled.items) |d| if (std.mem.eql(u8, d, name)) return true;
    return false;
}

/// The `enable` builtin: turns builtins off with `-n` and on again, and lists them.
pub fn enable(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    var off = false;
    var all = false;
    var special = false;
    var i: u32 = 1;
    while (i < argv.len and argv[i].len > 1 and argv[i][0] == '-') : (i += 1) {
        if (std.mem.eql(u8, argv[i], "--")) {
            i += 1;
            break;
        }
        for (argv[i][1..]) |c| switch (c) {
            'n' => off = true,
            'a' => all = true,
            's' => special = true,
            'p' => {},
            else => {
                sh.report("enable: -{c}: invalid option", .{c});
                sh.usage("enable: usage: enable [-a] [-dnps] [-f filename] [name ...]", .{});
                return 2;
            },
        };
    }
    if (i >= argv.len) {
        for (builtin_names) |b| {
            const is_off = disabled(sh, b);
            if (!all and is_off != off) continue;
            if (special and !builtins.isSpecial(b)) continue;
            const lead: Bytes = if (is_off) "enable -n" else "enable";
            try sh.print(1, "{s} {s}\n", .{ lead, b });
        }
        return 0;
    }
    var status: u8 = 0;
    for (argv[i..]) |name| {
        if (!builtins.isBuiltin(name)) {
            sh.report("enable: {s}: not a shell builtin", .{name});
            status = 1;
            continue;
        }
        try setDisabled(sh, name, off);
    }
    return status;
}

fn setDisabled(sh: *Shell, name: Bytes, off: bool) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const list = &sh.completion.disabled;
    for (list.items, 0..) |d, k| if (std.mem.eql(u8, d, name)) {
        if (!off) sh.gpa.free(list.orderedRemove(k));
        return;
    };
    if (off) try list.append(sh.gpa, try sh.gpa.dupe(u8, name));
}
