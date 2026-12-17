//! The `help` builtin: bash 5.3's `builtins/help.def` for the matching and the messages, and
//! its `shell_builtins` table for the topics, in that order, with their synopses.
//!
//! Only the synopses are here. bash's long help texts are not, so `help NAME` and `help -d`
//! print the synopsis line alone, and `help` with no pattern prints nothing.
const std = @import("std");
const assert = std.debug.assert;
const interp = @import("interp.zig");
const glob = @import("glob.zig");
const builtins = @import("builtins.zig");
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;

/// Each topic and its synopsis, in the order bash lists them.
const topics = [_]struct { Bytes, Bytes }{
    .{ "!", "! PIPELINE" },
    .{ "%", "job_spec [&]" },
    .{ "(( ... ))", "(( expression ))" },
    .{ ".", ". [-p path] filename [arguments]" },
    .{ ":", ":" },
    .{ "[", "[ arg... ]" },
    .{ "[[ ... ]]", "[[ expression ]]" },
    .{ "alias", "alias [-p] [name[=value] ... ]" },
    .{ "bg", "bg [job_spec ...]" },
    .{
        "bind",
        "bind [-lpsvPSVX] [-m keymap] [-f filename] [-q name] [-u name] [-r keyseq] [-x " ++
            "keyseq:shell-command] [keyseq:readline-function or readline-command]",
    },
    .{ "break", "break [n]" },
    .{ "builtin", "builtin [shell-builtin [arg ...]]" },
    .{ "caller", "caller [expr]" },
    .{ "case", "case WORD in [PATTERN [| PATTERN]...) COMMANDS ;;]... esac" },
    .{ "cd", "cd [-L|[-P [-e]]] [-@] [dir]" },
    .{ "command", "command [-pVv] command [arg ...]" },
    .{
        "compgen",
        "compgen [-V varname] [-abcdefgjksuv] [-o option] [-A action] [-G globpat] [-W " ++
            "wordlist] [-F function] [-C command] [-X filterpat] [-P prefix] [-S suffix] " ++
            "[word]",
    },
    .{
        "complete",
        "complete [-abcdefgjksuv] [-pr] [-DEI] [-o option] [-A action] [-G globpat] [-W " ++
            "wordlist] [-F function] [-C command] [-X filterpat] [-P prefix] [-S suffix] " ++
            "[name ...]",
    },
    .{ "compopt", "compopt [-o|+o option] [-DEI] [name ...]" },
    .{ "continue", "continue [n]" },
    .{ "coproc", "coproc [NAME] command [redirections]" },
    .{
        "declare",
        "declare [-aAfFgiIlnrtux] [name[=value] ...] or declare -p [-aAfFilnrtux] [name " ++
            "...]",
    },
    .{ "dirs", "dirs [-clpv] [+N] [-N]" },
    .{ "disown", "disown [-h] [-ar] [jobspec ... | pid ...]" },
    .{ "echo", "echo [-neE] [arg ...]" },
    .{ "enable", "enable [-a] [-dnps] [-f filename] [name ...]" },
    .{ "eval", "eval [arg ...]" },
    .{ "exec", "exec [-cl] [-a name] [command [argument ...]] [redirection ...]" },
    .{ "exit", "exit [n]" },
    .{ "export", "export [-fn] [name[=value] ...] or export -p [-f]" },
    .{ "false", "false" },
    .{ "fc", "fc [-e ename] [-lnr] [first] [last] or fc -s [pat=rep] [command]" },
    .{ "fg", "fg [job_spec]" },
    .{ "for", "for NAME [in WORDS ... ] ; do COMMANDS; done" },
    .{ "for ((", "for (( exp1; exp2; exp3 )); do COMMANDS; done" },
    .{ "function", "function name { COMMANDS ; } or name () { COMMANDS ; }" },
    .{ "getopts", "getopts optstring name [arg ...]" },
    .{ "hash", "hash [-lr] [-p pathname] [-dt] [name ...]" },
    .{ "help", "help [-dms] [pattern ...]" },
    .{
        "history",
        "history [-c] [-d offset] [n] or history -anrw [filename] or history -ps arg " ++
            "[arg...]",
    },
    .{
        "if",
        "if COMMANDS; then COMMANDS; [ elif COMMANDS; then COMMANDS; ]... [ else " ++
            "COMMANDS; ] fi",
    },
    .{ "jobs", "jobs [-lnprs] [jobspec ...] or jobs -x command [args]" },
    .{ "kill", "kill [-s sigspec | -n signum | -sigspec] pid | jobspec ... or kill -l [sigspec]" },
    .{ "let", "let arg [arg ...]" },
    .{ "local", "local [option] name[=value] ..." },
    .{ "logout", "logout [n]" },
    .{
        "mapfile",
        "mapfile [-d delim] [-n count] [-O origin] [-s count] [-t] [-u fd] [-C callback] " ++
            "[-c quantum] [array]",
    },
    .{ "popd", "popd [-n] [+N | -N]" },
    .{ "printf", "printf [-v var] format [arguments]" },
    .{ "pushd", "pushd [-n] [+N | -N | dir]" },
    .{ "pwd", "pwd [-LP]" },
    .{
        "read",
        "read [-Eers] [-a array] [-d delim] [-i text] [-n nchars] [-N nchars] [-p prompt] " ++
            "[-t timeout] [-u fd] [name ...]",
    },
    .{
        "readarray",
        "readarray [-d delim] [-n count] [-O origin] [-s count] [-t] [-u fd] [-C " ++
            "callback] [-c quantum] [array]",
    },
    .{ "readonly", "readonly [-aAf] [name[=value] ...] or readonly -p" },
    .{ "return", "return [n]" },
    .{ "select", "select NAME [in WORDS ... ;] do COMMANDS; done" },
    .{ "set", "set [-abefhkmnptuvxBCEHPT] [-o option-name] [--] [-] [arg ...]" },
    .{ "shift", "shift [n]" },
    .{ "shopt", "shopt [-pqsu] [-o] [optname ...]" },
    .{ "source", "source [-p path] filename [arguments]" },
    .{ "suspend", "suspend [-f]" },
    .{ "test", "test [expr]" },
    .{ "time", "time [-p] pipeline" },
    .{ "times", "times" },
    .{ "trap", "trap [-Plp] [[action] signal_spec ...]" },
    .{ "true", "true" },
    .{ "type", "type [-afptP] name [name ...]" },
    .{
        "typeset",
        "typeset [-aAfFgiIlnrtux] name[=value] ... or typeset -p [-aAfFilnrtux] [name " ++
            "...]",
    },
    .{ "ulimit", "ulimit [-SHabcdefiklmnpqrstuvxPRT] [limit]" },
    .{ "umask", "umask [-p] [-S] [mode]" },
    .{ "unalias", "unalias [-a] name [name ...]" },
    .{ "unset", "unset [-f] [-v] [-n] [name ...]" },
    .{ "until", "until COMMANDS; do COMMANDS-2; done" },
    .{ "variables", "variables - Names and meanings of some shell variables" },
    .{ "wait", "wait [-fn] [-p var] [id ...]" },
    .{ "while", "while COMMANDS; do COMMANDS-2; done" },
    .{ "{ ... }", "{ COMMANDS ; }" },
};

/// The `help` builtin.
pub fn help(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    var args = argv[1..];
    for (0..argv.len) |_| {
        if (args.len == 0 or args[0].len < 2 or args[0][0] != '-') break;
        if (std.mem.eql(u8, args[0], "--")) {
            args = args[1..];
            break;
        }
        for (args[0][1..]) |c| if (std.mem.findScalar(u8, "dms", c) == null) {
            builtins.fail(sh, "help", "-{c}: invalid option", .{c});
            sh.usage("help: usage: help [-dms] [pattern ...]", .{});
            return 2;
        };
        args = args[1..];
    }
    if (args.len == 0) return 0;
    const a = sh.alloc();
    if (glob.special(args[0], null, true)) {
        const plural: Bytes = if (args.len > 1) "s" else "";
        const joined = try std.mem.join(a, ", ", args);
        try sh.print(1, "Shell commands matching keyword{s} `{s}'\n\n", .{ plural, joined });
    }
    var found = false;
    for (args) |pattern| {
        if (try show(sh, pattern)) found = true;
    }
    if (found) return 0;
    const last = args[args.len - 1];
    builtins.fail(sh, "help", "no help topics match `{s}'.  Try `help help' or " ++
        "`man -k {s}' or `info {s}'.", .{ last, last, last });
    return 1;
}

/// Prints the topics `pattern` names: exact or pattern matches, or else prefix matches.
/// Returns whether any matched.
fn show(sh: *Shell, pattern: Bytes) Error!bool {
    assert(pattern.len <= std.math.maxInt(u32));
    assert(topics.len > 0);
    const a = sh.alloc();
    const compiled = try glob.compile(a, pattern, null, true);
    var found = false;
    for (topics) |t| {
        const exact = std.mem.eql(u8, pattern, t[0]);
        if (!exact and !try glob.matches(a, compiled, t[0], false)) continue;
        try sh.print(1, "{s}: {s}\n", .{ t[0], t[1] });
        found = true;
    }
    if (found) return true;
    for (topics) |t| {
        if (!std.mem.startsWith(u8, t[0], pattern)) continue;
        try sh.print(1, "{s}: {s}\n", .{ t[0], t[1] });
        found = true;
    }
    return found;
}

/// Answers `NAME --help` for a builtin that reads options, as bash's builtin_help does:
/// the synopsis and status 2. Returns null for any other command line.
pub fn option(sh: *Shell, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    if (argv.len < 2 or !std.mem.eql(u8, argv[1], "--help")) return null;
    // These builtins read no options, and bind warns first without line editing.
    for ([_]Bytes{ ":", "[", "bind", "echo", "false", "test", "true" }) |n| {
        if (std.mem.eql(u8, argv[0], n)) return null;
    }
    for (topics) |t| {
        if (!std.mem.eql(u8, argv[0], t[0])) continue;
        try sh.print(1, "{s}: {s}\n", .{ t[0], t[1] });
        return 2;
    }
    return null;
}
