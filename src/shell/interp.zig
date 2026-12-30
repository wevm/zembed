//! The shell interpreter: its state, descriptors, and a machine of frames that runs commands
//! one step at a time with no recursion. bash 5.3 Reference Manual, chapters 3 and 4.
//!
//! Each frame is one construct in progress: a program read one complete command at a time,
//! a list, a pipeline, a command with its redirections, a loop, a function call, a command
//! substitution or a subshell. A step either finishes its frame or pushes another. Control
//! flow (`break`, `continue`, `return`, `exit` and `set -e`) unwinds frames to the one that
//! owns it. A subshell copies the state it may change and restores it when it ends.
//!
//! Pipeline stages run one after another, each on the output of the one before, since the
//! shell runs no host processes. Each stage still runs in its own subshell.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const files = @import("files");
const utils = @import("utils");
const syntax = @import("syntax.zig");
const Bump = @import("bump.zig").Bump;
const vars = @import("vars.zig");
const arithmetic = @import("arith.zig");
const glob = @import("glob.zig");
const expand = @import("expand.zig");
const builtins = @import("builtins.zig");
/// A Wasm engine optimizes each hot function whole, so a dispatch loop keeps its arms out of line
/// there. Native builds inline them, which ran `arith` 7% faster.
const outline = if (@import("builtin").cpu.arch.isWasm()) .never_inline else .auto;
const dirstack = @import("dirstack.zig");
const metadata = @import("meta.zig");
const printer = @import("print.zig");
const history = @import("history.zig");
const bind = @import("bind.zig");
const prompt = @import("prompt.zig");
const completion = @import("complete.zig");
const jobs = @import("jobs.zig");
const ulimits = @import("ulimit.zig");
const procfs = @import("proc.zig");
const regex = @import("regex.zig");
const hash = @import("hash.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Command = syntax.Command;
const Word = syntax.Word;

pub const Error = expand.Error;

/// The most open descriptors. Descriptors 10 and above hold `{name}>` and `exec N>`.
pub const max_fd = 256;
/// The deepest stack of frames: nested calls, substitutions and compound commands.
pub const max_frames = 4096;

/// Where bytes written to a descriptor go.
pub const Out = struct {
    /// `full` is /dev/full, which refuses every write as a full disk does.
    kind: enum { capture, file, discard, full },
    data: std.ArrayList(u8) = .empty,
    path: Bytes = "",
    /// A pipe to a later command. Past `limit` bytes its writer receives SIGPIPE, as a
    /// reader that stopped reading leaves it, so a writer that never ends still stops.
    pipe: bool = false,
    /// The bytes the pipe holds before its writer receives SIGPIPE.
    limit: u32 = pipe_limit,
    /// The writer reached `limit`, so the pipe ends before the writer's output did.
    overflowed: bool = false,
    /// The pipeline stage that reads the pipe ended, so the next write raises SIGPIPE.
    closed: bool = false,
    /// The write end of a kernel pipe, which the kernel frees.
    shared: bool = false,
    /// A write to /dev/full or to a file failed since the command started.
    failed: bool = false,
    /// The `strerror` text of the failed write.
    reason: Bytes = "No space left on device",
    /// The offset of a file opened without O_APPEND, where its next write lands, as one
    /// open file description keeps it. Null appends.
    offset: ?u64 = null,
    /// The pipe's reader stops after this many lines, or bytes with `stop_bytes`, as
    /// `head` does, and where in `data` it stops once the pipe holds that much.
    stop_count: ?u64 = null,
    stop_bytes: bool = false,
    stop_at: ?u32 = null,
    stop_lines: u64 = 0,
};

/// The long options bash accepts at invocation.
const long_options = std.StaticStringMap(void).initComptime(.{
    .{"debug"},     .{"debugger"},     .{"dump-po-strings"}, .{"dump-strings"}, .{"help"},
    .{"init-file"}, .{"login"},        .{"noediting"},       .{"noprofile"},    .{"norc"},
    .{"posix"},     .{"pretty-print"}, .{"rcfile"},          .{"restricted"},   .{"verbose"},
    .{"version"},
});

/// The machine bash names in MACHTYPE and `--version`: the one the goldens of
/// tests/shell were recorded on.
const machine = "aarch64-unknown-linux-gnu";

/// The first line of `bash --version` (version.c, show_shell_version).
pub const version_line = "GNU bash, version 5.3.9(1)-release (" ++ machine ++ ")";

/// What `bash --version` prints (version.c, show_shell_version).
const version_text = version_line ++ "\n" ++
    "Copyright (C) 2025 Free Software Foundation, Inc.\n" ++
    "License GPLv3+: GNU GPL version 3 or later <http://gnu.org/licenses/gpl.html>\n\n" ++
    "This is free software; you are free to change and redistribute it.\n" ++
    "There is NO WARRANTY, to the extent permitted by law.\n";

/// The lines `bash --help` adds after the usage text (shell.c, show_shell_usage).
const help_tail = "Type `{s} -c \"help set\"' for more information about shell options.\n" ++
    "Type `{s} -c help' for more information about shell builtin commands.\n" ++
    "Use the `bashbug' command to report bugs.\n\n" ++
    "bash home page: <http://www.gnu.org/software/bash>\n" ++
    "General help using GNU software: <http://www.gnu.org/gethelp/>\n";

/// The usage text bash prints after an invalid invocation option.
const usage_text =
    "Usage:\t{s} [GNU long option] [option] ...\n" ++
    "\t{s} [GNU long option] [option] script-file ...\n" ++
    "GNU long options:\n\t--debug\n\t--debugger\n\t--dump-po-strings\n\t--dump-strings\n" ++
    "\t--help\n\t--init-file\n\t--login\n\t--noediting\n\t--noprofile\n\t--norc\n" ++
    "\t--posix\n\t--pretty-print\n\t--rcfile\n\t--restricted\n\t--verbose\n" ++
    "\t--version\nShell options:\n" ++
    "\t-ilrsD or -c command or -O shopt_option\t\t(invocation only)\n" ++
    "\t-abefhkmnptuvxBCEHPT or -o option\n";

/// The longest chain of namerefs a lookup follows.
const max_refs = 16;
/// The namerefs one lookup follows, bash's NAMEREF_MAX in variables.h.
const max_nameref_depth = 8;

/// The children a CHLD trap runs for at most, before the oldest merge as signals merge.
const max_chld = 1024;

/// The /etc/passwd of the Debian container the goldens were recorded in: base-passwd's
/// users and the recording user, which `compgen -A user` lists in this order.
pub const etc_passwd = "root:x:0:0:root:/root:/bin/bash\n" ++
    "daemon:x:1:1:daemon:/usr/sbin:/usr/sbin/nologin\n" ++
    "bin:x:2:2:bin:/bin:/usr/sbin/nologin\n" ++
    "sys:x:3:3:sys:/dev:/usr/sbin/nologin\n" ++
    "sync:x:4:65534:sync:/bin:/bin/sync\n" ++
    "games:x:5:60:games:/usr/games:/usr/sbin/nologin\n" ++
    "man:x:6:12:man:/var/cache/man:/usr/sbin/nologin\n" ++
    "lp:x:7:7:lp:/var/spool/lpd:/usr/sbin/nologin\n" ++
    "mail:x:8:8:mail:/var/mail:/usr/sbin/nologin\n" ++
    "news:x:9:9:news:/var/spool/news:/usr/sbin/nologin\n" ++
    "uucp:x:10:10:uucp:/var/spool/uucp:/usr/sbin/nologin\n" ++
    "proxy:x:13:13:proxy:/bin:/usr/sbin/nologin\n" ++
    "www-data:x:33:33:www-data:/var/www:/usr/sbin/nologin\n" ++
    "backup:x:34:34:backup:/var/backups:/usr/sbin/nologin\n" ++
    "list:x:38:38:Mailing List Manager:/var/list:/usr/sbin/nologin\n" ++
    "irc:x:39:39:ircd:/run/ircd:/usr/sbin/nologin\n" ++
    "_apt:x:42:65534::/nonexistent:/usr/sbin/nologin\n" ++
    "nobody:x:65534:65534:nobody:/nonexistent:/usr/sbin/nologin\n" ++
    "spec:x:1000:1000::/home/spec:/bin/sh\n";

/// The bytes a pipe holds before its writer receives SIGPIPE. A simple stage runs to its end
/// before the next starts, so a pipe holds the whole output of a writer whose reader reads it all:
/// 16 MiB lets `cat` pass a large log through while a writer that never ends still stops.
/// A process holds at most an eighth of its memory in one pipe (`pipeCap`), so the two
/// pipes around a stage and the growth of each stay within its state's half.
const pipe_limit = 16 << 20;

/// The bytes a pipe holds when the shell runs a compound stage itself, because the run holds
/// no room for another process or pipe. A loop pays a command per line, so `while true; do
/// echo y; done | read x` stops after 1 MiB instead of after 8 million commands.
const loop_pipe_limit = 1 << 20;

/// The bytes an endless device such as /dev/zero reads as: a little more than a reader in
/// 8 KiB blocks takes past 1 MiB, which every bounded reader stops within.
const device_bytes = (1 << 20) + 4096;

/// The scanner of `getopts`, as bash's builtins/getopt.c keeps it: the next word, and the
/// word and offset of the next letter, where offset 0 means none.
pub const Getopt = struct {
    index: u32 = 0,
    cur: u32 = 0,
    char: u32 = 0,

    /// Starts the scan again from an assigned OPTIND, as bash's sv_optind does: 1, a
    /// negative or an empty value starts from the first word.
    pub fn reset(g: *Getopt, value: Bytes) void {
        assert(value.len <= std.math.maxInt(u32));
        const n = std.fmt.parseInt(i64, std.mem.trim(u8, value, " \t\n"), 10) catch 0;
        g.index = if (n < 0 or n == 1) 0 else @intCast(@min(n, std.math.maxInt(u32)));
        g.char = 0;
        assert(g.index != 1);
    }
};

/// Bytes a descriptor reads, with a cursor its duplicates share.
pub const In = struct {
    data: Bytes,
    pos: u32 = 0,
    /// The read end of a kernel pipe, which the kernel frees and refreshes before a read.
    shared: bool = false,
    /// The input a shell reads its program from. A host command or a utility, which may
    /// not read it, leaves its position where the parser put it.
    feed: bool = false,
    /// A pipe that a process substitution or a coprocess reads, which `test -p` reports.
    pipe: bool = false,
    /// A directory, which opens for reading and fails each read with EISDIR.
    directory: bool = false,
    /// The pipe's writer reached the pipe's bound, so the data ends before its output did.
    overflowed: bool = false,
};

pub const Open = union(enum) { out: *Out, in: *In, both: struct { in: *In, out: *Out } };

pub const Options = struct {
    errexit: bool = false,
    nounset: bool = false,
    xtrace: bool = false,
    pipefail: bool = false,
    noglob: bool = false,
    noclobber: bool = false,
    allexport: bool = false,
    verbose: bool = false,
    noexec: bool = false,
    posix: bool = false,
    braceexpand: bool = true,
    hashall: bool = true,
    errtrace: bool = false,
    functrace: bool = false,
    keyword: bool = false,
    onecmd: bool = false,
    physical: bool = false,
    notify: bool = false,
    privileged: bool = false,
    interactive: bool = false,
    history: bool = false,
    monitor: bool = false,
    histexpand: bool = false,
    /// A restricted shell, as `set -r` and `bash -r` make it.
    restricted: bool = false,
    /// The line editing modes, which turn each other off.
    emacs: bool = false,
    vi: bool = false,
    nullglob: bool = false,
    failglob: bool = false,
    extglob: bool = false,
    dotglob: bool = false,
    nocaseglob: bool = false,
    nocasematch: bool = false,
    globstar: bool = false,
    lastpipe: bool = false,
    expand_aliases: bool = false,
    inherit_errexit: bool = false,
    xpg_echo: bool = false,
    globskipdots: bool = true,
    extquote: bool = true,
    sourcepath: bool = true,
    shift_verbose: bool = false,
    patsub_replacement: bool = true,
    /// The `shopt` options the shell stores but does not act on, by their index in the
    /// builtin's table.
    bits: u64 = 0,
};

/// A function: its body, its text, and the file that defined it, as `BASH_SOURCE` reports.
/// The time one write takes on the shell's clock.
const tick_ns: i64 = 1_000_000;
/// What a job adds to its parent's `$RANDOM` state, so their sequences differ.
const child_seed: u32 = 0x9e37_79b9;

/// Whether a descriptor table writes to `out`.
fn fdsWrite(fds: *const [max_fd]?Open, out: *const Out) bool {
    assert(fds.len == max_fd);
    assert(max_fd > 2);
    for (fds) |slot| {
        const open = slot orelse continue;
        switch (open) {
            .out => |o| if (o == out) return true,
            .both => |b| if (b.out == out) return true,
            .in => {},
        }
    }
    return false;
}

pub const Function = struct {
    body: *const Command,
    source: Bytes,
    file: Bytes = "main",
    /// `declare -fx`: `env` lists the function as `BASH_FUNC_NAME%%`.
    exported: bool = false,
    /// `declare -ft`: the function inherits the DEBUG and RETURN traps.
    trace: bool = false,
    /// `readonly -f`: no definition replaces the function and unset keeps it.
    readonly: bool = false,
};

/// Trap slots: EXIT is 0, signals take their numbers, and the shell's own conditions follow.
pub const trap_debug = 65;
pub const trap_err = 66;
pub const trap_return = 67;
pub const trap_count = 68;

/// The state a subshell copies and restores.
pub const Env = struct {
    vars: vars.Store,
    functions: std.StringHashMapUnmanaged(Function) = .empty,
    aliases: std.StringHashMapUnmanaged([]u8) = .empty,
    positional: std.ArrayList([]u8) = .empty,
    options: Options = .{},
    cwd: []u8,
    traps: [trap_count]?[]u8 = @splat(null),
    /// The scanner of `getopts`, which a subshell copies and cannot move for its parent.
    getopt: Getopt = .{},
    /// The children that ended since the CHLD trap last ran, whose traps run between
    /// commands.
    chld: u32 = 0,
    fds: [max_fd]?Open = @splat(null),
    dirs: std.ArrayList([]u8) = .empty,
    umask: u32 = 0o022,
    /// `$0`, which also prefixes the shell's error messages.
    arg0: []u8,
    /// The shell runs a `-c` string, which `$-` reports.
    mode_c: bool = false,
    /// The shell runs a script file, which the call stack names instead of `main`.
    script: bool = false,
    /// The process's pid (`$BASHPID`), its parent's, and the shell's (`$$`).
    pid: u32 = jobs.main_pid,
    ppid: u32 = jobs.parent_pid,
    top: u32 = jobs.main_pid,
    /// The pid whose jobs `jobs` lists besides the process's own: a subshell lists its shell's.
    owner: u32 = jobs.main_pid,
    /// The process runs one simple command, which a nested shell replaces, keeping the pid.
    exec: bool = false,
    /// Signals ignored when the shell started, which `trap` cannot catch: bit N is signal N.
    ignored: u64 = 0,
    /// Signals an asynchronous list ignores without job control. A trap may still catch
    /// them, and `trap -p` does not list them, as bash's set_signal_async_ignored keeps them.
    async_ignored: u64 = 0,
    /// The process group, which a job control shell gives each job of its own.
    pgid: u32 = jobs.main_pid,
    /// Where the working directory now is after a rename moved it, which relative paths
    /// and `pwd -P` follow, as the kernel's working directory follows its inode. `cwd`
    /// keeps the logical name.
    phys: ?[]u8 = null,
    /// A substitution under job control ignores SIGTSTP, SIGTTIN and SIGTTOU, as bash's
    /// make_child does for a child it puts in no process group of its own.
    tty_ignored: bool = false,
    /// The number `\#` in a prompt shows: one more than the commands the shell read.
    commands: u32 = 1,
    /// The resource limits `ulimit` reports and sets.
    limits: ulimits.Limits = .{},
    /// The traps of the shell a subshell copies, which `trap -p` lists until one changes.
    inherited: [trap_count]?[]u8 = @splat(null),
    /// The command paths `hash` reports, which a PATH search records.
    hashed: hash.Table = .{},

    fn clone(self: *const Env, gpa: Allocator) Error!Env {
        assert(self.positional.items.len <= max_len);
        var out: Env = .{
            .vars = try self.vars.clone(gpa),
            .cwd = try gpa.dupe(u8, self.cwd),
            .phys = if (self.phys) |p| try gpa.dupe(u8, p) else null,
            .options = self.options,
            .fds = self.fds,
            .umask = self.umask,
            .arg0 = try gpa.dupe(u8, self.arg0),
            .mode_c = self.mode_c,
            .script = self.script,
            .pid = self.pid,
            .ppid = self.ppid,
            .top = self.top,
            .owner = self.owner,
            .exec = self.exec,
            .ignored = self.ignored,
            .async_ignored = self.async_ignored,
            .pgid = self.pgid,
            .tty_ignored = self.tty_ignored,
            .limits = self.limits,
            .commands = self.commands,
            .getopt = self.getopt,
        };
        out.hashed = try self.hashed.clone(gpa);
        var fit = self.functions.iterator();
        while (fit.next()) |e| try out.functions.put(
            gpa,
            try gpa.dupe(u8, e.key_ptr.*),
            e.value_ptr.*,
        );
        var ait = self.aliases.iterator();
        while (ait.next()) |e| try out.aliases.put(
            gpa,
            try gpa.dupe(u8, e.key_ptr.*),
            try gpa.dupe(u8, e.value_ptr.*),
        );
        for (self.positional.items) |p| try out.positional.append(gpa, try gpa.dupe(u8, p));
        for (self.traps, &out.traps) |t, *o| o.* = if (t) |text| try gpa.dupe(u8, text) else null;
        for (self.inherited, &out.inherited) |t, *o| {
            o.* = if (t) |text| try gpa.dupe(u8, text) else null;
        }
        for (self.dirs.items) |d| try out.dirs.append(gpa, try gpa.dupe(u8, d));
        assert(out.positional.items.len == self.positional.items.len);
        return out;
    }

    fn deinit(self: *Env, gpa: Allocator) void {
        assert(self.positional.items.len <= max_len);
        assert(self.cwd.len <= max_len);
        self.vars.deinit();
        var fit = self.functions.keyIterator();
        while (fit.next()) |k| gpa.free(k.*);
        self.functions.deinit(gpa);
        var ait = self.aliases.iterator();
        while (ait.next()) |e| {
            gpa.free(e.key_ptr.*);
            gpa.free(e.value_ptr.*);
        }
        self.aliases.deinit(gpa);
        for (self.positional.items) |p| gpa.free(p);
        self.positional.deinit(gpa);
        for (self.traps) |t| if (t) |text| gpa.free(text);
        for (self.inherited) |t| if (t) |text| gpa.free(text);
        for (self.dirs.items) |d| gpa.free(d);
        self.dirs.deinit(gpa);
        self.hashed.deinit(gpa);
        gpa.free(self.cwd);
        if (self.phys) |p| gpa.free(p);
        gpa.free(self.arg0);
        self.* = undefined;
    }
};

/// An assignment operand of a declaration builtin: its word and its expanded value, or null
/// for an array value, which expands when it is assigned.
pub const Decl = struct {
    raw: Bytes,
    value: ?Bytes,
    /// Whether the assignment came from an expansion, as `declare "$x"` passes it.
    quoted: bool = false,
    /// IFS as the words expanded, before the assignments that prefix the builtin took
    /// effect, which splits a compound value.
    ifs: Bytes = " \t\n",
};

/// A command substitution's output, found by the address of its text in the word.
/// A substitution's result, keyed by the address of its text. `src` is that text, which a
/// copy made by brace expansion matches instead of the address.
pub const Sub = struct { at: usize, text: Bytes, src: Bytes = "" };

/// Control flow that unwinds frames: the kind, and for loops how many levels.
pub const Unwind = struct { kind: enum { brk, cont, ret, exit, discard }, count: u32 = 1 };

/// The host's answer to commands the shell does not know.
pub const Host = struct {
    context: ?*anyopaque = null,
    command: *const fn (?*anyopaque, HostCall, *std.Io.Writer, *std.Io.Writer) ?u8,
    /// A manual run stops all its processes before the next command or file effect.
    stopped: ?*const bool = null,
    /// Set by `command` when its answer comes later. The whole script then returns with its
    /// frames kept, and the next step asks `command` again with the same call.
    waiting: ?*const bool = null,
};
pub const HostCall = struct {
    argv: []const Bytes,
    cwd: Bytes,
    stdin: Bytes,
    env: []const utils.Entry,
    /// The calling process's fuel. A host that runs the command itself, such as `python -c`,
    /// spends from it, so the command shares the script's budget.
    fuel: *u64,
    /// The calling process's budgeted allocator and the bytes a nested process may hold,
    /// half the caller's, so the command's memory counts against the script's.
    gpa: Allocator,
    memory: u32,
    /// Set by a host whose command leaves its standard input to the next reader.
    unread: *bool,
    /// The run may wait for the answer. A shell inside a tool, such as awk's `system`, may not,
    /// since the tool keeps no frames.
    waits: bool,
};

const Program = struct {
    arena: *Bump,
    /// The parser's scratch for command lists, which `arena`'s tree never points into.
    scratch: *Bump,
    /// On the heap, so a frame stays the size of the largest other kind.
    parser: *syntax.Parser,
    /// The text as given. Alias expansion replaces the parser's copy, which the arena holds.
    src: Bytes,
    kind: enum { main, eval, source, sub, trap },
    started: bool = false,
    /// The program read its end or ran `exit`, and runs its EXIT trap before it ends.
    ending: bool = false,
    /// The status a trap restores when it ends.
    status: u8 = 0,
    /// A DEBUG trap, which runs no DEBUG trap inside itself.
    debug: bool = false,
    /// An ERR trap, which runs no ERR trap inside itself.
    err: bool = false,
    /// A RETURN trap, which runs no RETURN trap inside itself.
    ret: bool = false,
    /// The EXIT trap, whose bare `exit` keeps the status from before it.
    on_exit: bool = false,
    /// A sourced file ran its RETURN trap and ends.
    returned: bool = false,
    /// `eval` text, which goes on with its next line after an error that drops the rest of a
    /// line, as a sourced file does.
    discards: bool = false,
    /// The PIPESTATUS a trap restores when it ends, which the program owns.
    pipestatus: []const u8 = &.{},
    /// A sourced file's name and the line of the `source` command.
    file: Bytes = "",
    line: u32 = 0,
    /// An interactive shell's input: each line read echoes after a prompt on stderr.
    prompts: bool = false,
    /// The standard input a shell reads its program from, which a command such as `read`
    /// reads on from where the parser stopped, at `feed_base` plus the parser's offset.
    feed: ?*In = null,
    feed_base: u32 = 0,
    /// The history file loads before the first command, after the startup file ran.
    load_history: bool = false,
    /// PROMPT_COMMAND ran before the primary prompt of the next command.
    prompted: bool = false,
    /// The `$_` that PROMPT_COMMAND leaves as it was.
    underscore: ?Bytes = null,
};

const List = struct {
    cmds: []const Command,
    i: u32 = 0,
    end: u32 = 0,
    running: bool = false,
    exempt: bool = false,
    negate: bool = false,
    /// `time` reports when the pipeline ends, in the POSIX format for `time -p`.
    timed: bool = false,
    time_posix: bool = false,
    /// `set -e` exits after the ERR trap that runs first.
    exit_after: bool = false,
    /// The ERR trap runs once more, for a failed subshell that ends a pipeline.
    err_again: ?u8 = null,
    /// The ERR trap was set when the pipeline started, as bash reads it before a command.
    err_set: bool = false,
};

const Pipeline = struct {
    cmds: []const Command,
    k: u32 = 0,
    out: ?*Out = null,
    input: ?*In = null,
    statuses: std.ArrayList(u8) = .empty,
    /// The descriptors a last command run in the shell itself replaced, as `lastpipe` runs it.
    saved: ?[3]?Open = null,
    /// The DEBUG trap ran for the next command, which the shell runs before it forks.
    debugged: bool = false,
    /// A signal to the process group, which reaches the later stages too, since bash runs
    /// them at once.
    group_sig: u32 = 0,
    /// The stages that run as processes, which the pipeline reaps after its last stage.
    stages: std.ArrayList(Stage) = .empty,
    /// The stage that started last runs as a process.
    spawned: bool = false,
    /// The last stage ended, and the pipeline waits for the stages that run as processes.
    ending: bool = false,
};

/// A pipeline stage that runs as a process, so it parks on a full pipe while the
/// next stage reads it. The pipeline frees its input once the process ends, since the
/// process reads it until then.
const Stage = struct {
    /// Zero once the pipeline reaped the process.
    pid: u32,
    /// The index of its status in the pipeline's statuses.
    slot: u32,
    pipe: *jobs.Pipe,
    input: ?*In,
};

/// A tool that parked on a full or empty pipe mid-stream: its exec frame calls `tool` again
/// on `argv` once the pipe drains or fills, with the scratch released to `mark`. The tool
/// reads its progress back with `unpark`.
pub const Resume = struct {
    tool: builtins.Tool,
    argv: []const Bytes,
    /// The operand the tool reads.
    item: u32 = 0,
    /// The progress within the operand: its offset, numbers written or bytes written.
    offset: u128 = 0,
    /// The status of the operands before.
    status: u8 = 0,
    /// Counts the tool carries from one call to the next, such as `wc`'s totals.
    values: [6]u64 = @splat(0),
    mark: u32 = 0,
};

/// Saved state a command restores when it ends: a descriptor or a variable.
const Saved = union(enum) { fd: struct { fd: u32, open: ?Open }, cond: u32 };

const Exec = struct {
    cmd: *const Command,
    phase: u8 = 0,
    subs: std.ArrayList(Sub) = .empty,
    pending: []const Bytes = &.{},
    next_sub: u32 = 0,
    /// How many of `pending` the redirections hold, which come first.
    redirect_subs: u32 = 0,
    /// The redirections are in place, which a compound command does before its words.
    redirected: bool = false,
    saved: std.ArrayList(Saved) = .empty,
    /// Descriptor targets the redirections opened, freed when the command ends.
    owned: std.ArrayList(Open) = .empty,
    /// Assignments before the command live in a scope that ends with it.
    scoped: bool = false,
    /// `exec CMD` ends the shell when its command ends.
    exit_after: bool = false,
    keep_fds: bool = false,
    /// Loop and conditional progress: the clause, the item or the word index.
    index: u32 = 0,
    items: []const Bytes = &.{},
    step: u8 = 0,
    /// The scratch mark each loop iteration releases to.
    mark: u32 = 0,
    /// A DEBUG trap ran before the command, so `extdebug` may skip it.
    debugged: bool = false,
    /// The value `$_` takes when the command ends: its last argument.
    last: ?Bytes = null,
    /// A simple command's expanded words, which expand before its redirections as bash's
    /// execute_simple_command does, so an expansion error and xtrace reach the old stderr.
    argv: ?[]const Bytes = null,
    /// The `>(cmd)` substitutions whose commands start when the command ends, each with the
    /// pipe the command writes.
    outsubs: std.ArrayList(OutSub) = .empty,
    /// The tool that parked on a pipe, which phase 5 calls again.
    parked: ?Resume = null,
};

const OutSub = struct { text: Bytes, out: *Out };

const Call = struct {
    positional: std.ArrayList([]u8),
    name: Bytes,
    loops: u32,
    /// The line of the call and the file of the function, for `caller` and `BASH_SOURCE`.
    line: u32 = 0,
    file: Bytes = "",
    /// `source FILE ARGS` sets positional parameters in a frame the call stack leaves out.
    hidden: bool = false,
    /// The caller's ERR trap, which a function without `set -E` runs without.
    err_trap: ?[]u8 = null,
    /// The caller's RETURN trap, which a function without `set -T` or `declare -t` runs
    /// without.
    return_trap: ?[]u8 = null,
    /// The function ran its RETURN trap and ends.
    returned: bool = false,
};

/// One entry of the call stack, innermost first, as FUNCNAME and `caller` read it.
pub const StackEntry = struct { name: Bytes, file: Bytes, line: u32 };

const Capture = struct {
    out: *Out,
    /// The address of the substitution's text, which `Sub.at` matches.
    at: usize,
    /// The substitution's text, which `Sub.src` keeps.
    src: Bytes = "",
    requester: u32,
    /// The state the capture puts back, boxed so that every frame stays small to copy.
    saved: *Env,
    psub: bool = false,
    /// The name of the coprocess whose output this captures.
    coproc: ?Bytes = null,
    /// A `${ cmd; }` that runs in the shell itself, so `saved` only names its state, and
    /// `${| cmd; }` that yields REPLY instead of the output.
    funsub: bool = false,
    reply: bool = false,
    /// The standard output a `${ cmd; }` puts back.
    fd1: ?Open = null,
};

const Subshell = struct {
    /// The state the subshell puts back, boxed so that every frame stays small to copy.
    saved: *Env,
    fresh: bool = false,
    /// A pipeline stage whose command is itself a subshell, which bash runs in the stage's
    /// process, so `$BASH_SUBSHELL` counts the two once.
    uncounted: bool = false,
    /// The loops around a `( )` subshell, which `break` and `continue` inside it cannot leave.
    loops: ?u32 = null,
    /// The `$BASH_SUBSHELL` count a new shell process, which starts at 0, restores at its end.
    level: ?u32 = null,
};

/// The most `timeout` commands that nest.
pub const max_timeouts = 8;

/// A `timeout` command in progress: the frame of its command, the time left, the signal it
/// sends, and whether it sent it.
pub const Timeout = struct { frame: u32, left_ns: u64, sig: u8, preserve: bool, fired: bool };

const FrameKind = union(enum) {
    program: Program,
    list: List,
    pipeline: Pipeline,
    exec: Exec,
    call: Call,
    capture: Capture,
    subshell: Subshell,
};

/// One construct in progress, with the scratch mark and condition depth it restores.
const Frame = struct { mark: u32, cond: u32, kind: FrameKind };

/// Copies an associative array's pairs into `a`, so they outlive the array's clearing.
fn copyPairs(a: Allocator, v: *const vars.Var) Error![]const vars.Pair {
    assert(v.value == .assoc);
    const items = v.value.assoc.items;
    const out = try a.alloc(vars.Pair, items.len);
    for (items, out) |p, *o| {
        o.* = .{ .key = try a.dupe(u8, p.key), .value = try a.dupe(u8, p.value) };
    }
    assert(out.len == items.len);
    return out;
}

/// The value of `key` among `pairs`, or null when no pair holds it.
fn pairValue(pairs: []const vars.Pair, key: Bytes) ?Bytes {
    assert(pairs.len <= max_len);
    assert(key.len <= max_len);
    for (pairs) |p| if (std.mem.eql(u8, p.key, key)) return p.value;
    return null;
}

fn ioMessage(err: Error) Bytes {
    return switch (err) {
        error.NotFound => "No such file or directory",
        error.IsDirectory => "Is a directory",
        error.NotDirectory => "Not a directory",
        error.Denied => "Permission denied",
        error.Exists => "File exists",
        error.NotEmpty => "Directory not empty",
        else => "Input/output error",
    };
}

/// Whether `err` is a failed volume call, which no message reported yet.
fn unreported(err: Error) bool {
    return switch (err) {
        error.Storage, error.Denied, error.InvalidPath, error.NotFound, error.Unsupported => true,
        error.NotDirectory, error.IsDirectory, error.NotEmpty, error.Exists, error.Loop => true,
        error.InvalidText, error.InvalidRange, error.CrossDevice, error.Busy => true,
        else => false,
    };
}

pub const Shell = struct {
    gpa: Allocator,
    temp: std.heap.FixedBufferAllocator,
    ast: std.heap.ArenaAllocator,
    env: Env,
    frames: std.ArrayList(Frame) = .empty,
    /// The frames below this index copy the call and program frames of the shell that
    /// started this pipeline stage, which lookups such as FUNCNAME read and no step runs.
    base: u32 = 0,
    unwind: ?Unwind = null,
    status: u8 = 0,
    line: u32 = 0,
    cond: u32 = 0,
    loops: u32 = 0,
    last_bg: ?u32 = null,
    subshell: u32 = 0,
    /// The name `exec -a NAME` gives the command it runs, which a nested shell takes as `$0`.
    exec_name: ?Bytes = null,
    random: u32 = 12345,
    /// The state of `$SRANDOM`, a xorshift generator apart from `$RANDOM`.
    srandom: u32 = 0x2545_f491,
    /// The shell's clock in nanoseconds since the epoch: the volume's clock, advanced by each
    /// write and by `sleep`, so files written in turn have increasing times.
    now: i64 = 0,
    tree: ?*files.Volume,
    access: files.Access,
    /// The volume directory that stands for `/tmp`, which `resolve` maps it to.
    tmp: Bytes = "",
    /// Utilities the shell provides that PATH searches skip.
    hidden: []const Bytes = &.{},
    host: ?Host,
    stdout: *Out,
    stderr: *Out,
    stdin: *In,
    /// The fuel every process of the script spends, which the main process owns. A forked
    /// process shares it, so a pipeline or a background job cannot multiply the budget.
    fuel: *u64,
    /// The bytes this process may hold. A nested process takes half of it.
    memory: u32,
    pipestatus: std.ArrayList(u8) = .empty,
    /// The keymaps `bind` lists and changes, made on its first use.
    bind: ?*bind.State = null,
    /// Descriptors that `exec N>` and `{name}>` opened, the next one to try.
    next_fd: u32 = 10,
    /// A DEBUG trap runs, so commands inside it run no other.
    in_debug: bool = false,
    /// An ERR trap runs, so a failure inside it runs no other.
    in_err: bool = false,
    /// A RETURN trap runs, which starts no other.
    in_return: bool = false,
    /// The shell ran the DEBUG trap of a pipeline stage before it forked, so the stage's
    /// subshell, which keeps the trap under `set -T`, does not run it again.
    debug_ran: bool = false,
    /// The trap programs that run, so their commands leave BASH_COMMAND alone.
    trap_depth: u32 = 0,
    /// The builtin that ran met an error that ends a non-interactive POSIX shell even when
    /// its status is tested, if the builtin is a special one.
    special_error: bool = false,
    /// The last builtin failed an assignment, bash's EX_BADASSIGN, which a forked stage
    /// exits with as 260, that is 4.
    bad_assign: bool = false,
    /// A builtin wrote to a standard output open only for reading.
    bad_write: bool = false,
    /// The command read an endless device, so a pipe it writes to never drains and its
    /// writes end with SIGPIPE, as they would once the reader stops.
    endless: bool = false,
    /// The command an arithmetic error names before the expression: `((` or `let`.
    arith_label: Bytes = "",
    /// Compiled arithmetic by expression text, which `arith` fills and reads.
    arith_cache: arithmetic.Cache = .{},
    /// Arithmetic read an unset variable under `set -u`, which ends the shell as an unset
    /// parameter does.
    arith_unbound: bool = false,
    /// A redirection failed, which `set -e` checks even on a compound command.
    redirect_failed: bool = false,
    /// The status the last DEBUG trap ended with, which `extdebug` reads to skip a command.
    debug_status: u8 = 0,
    /// A signal `kill` sent the shell itself, which its trap or default action handles next.
    signal: u32 = 0,
    /// The command history, which the shell records while the `history` option is on.
    history: history.List = .{},
    /// Completion specifications and the builtins `enable -n` turned off.
    completion: completion.State = .{},
    /// Whether PATH searches use bash's default path, as `command -p` asks.
    default_path: bool = false,
    /// The assignment words a declaration builtin receives, with values expanded up front.
    decl: []const Decl = &.{},
    /// The path of the program a utility runs as, which its environment holds as `_`, as
    /// bash's put_command_name_into_env sets it. Running the utility clears it.
    program: Bytes = "",
    /// Whether the next program runs without `_`, as `exec` runs one: bash updates `_`
    /// unexported, so an exec'd program inherits none.
    bare: bool = false,
    /// The status before a `return` ran, which the RETURN trap reads as `$?`.
    before_return: ?u8 = null,
    /// The line of the last simple command, subshell, `((` or `[[`, outside the ERR trap.
    err_line: u32 = 0,
    /// The IFS that splits a declaration's compound value, which `ifs` returns while set.
    split_ifs: ?Bytes = null,
    /// Descriptor targets that outlive the command that opened them, as `exec 3>f` does.
    persist: std.ArrayList(Open) = .empty,
    /// The `timeout` commands in progress, innermost last. `sleep` spends their time.
    timeouts: [max_timeouts]Timeout = undefined,
    timeout_count: u32 = 0,
    /// The processes of this run, and this shell's among them.
    kernel: ?*jobs.Kernel = null,
    proc: ?*jobs.Proc = null,
    /// The untrapped signal that ended the shell.
    signal_end: u32 = 0,
    /// A probe of a utility's arguments (`probeArguments`): its first read of standard
    /// input, write to standard output or file request sets `probed`, and the write stops it.
    probe: bool = false,
    probed: bool = false,
    /// The progress of the tool call in progress: `resuming` holds what it parked with, and
    /// the tool sets `parking` to park. Each lasts only for the call.
    resuming: ?Resume = null,
    parking: ?Resume = null,

    pub fn alloc(sh: *Shell) Allocator {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        return sh.temp.allocator();
    }

    /// Writes `bytes` to descriptor `fd`. Writing to a closed descriptor fails silently.
    pub fn write(sh: *Shell, fd: u32, bytes: Bytes) Error!void {
        assert(fd < max_fd);
        if (bytes.len == 0) return;
        assert(bytes.len != 0);
        if (sh.probe and fd == 1) {
            sh.probed = true;
            return error.Limit;
        }
        const open = sh.env.fds[fd] orelse return;
        const o = switch (open) {
            .out => |o| o,
            .both => |b| if (b.out.kind == .file and b.in.pos < b.in.data.len) {
                return sh.writeAt(b.out, b.in, bytes);
            } else b.out,
            .in => {
                // A descriptor open only for reading refuses the write with EBADF.
                if (fd == 1) sh.bad_write = true;
                return;
            },
        };
        assert(o.data.items.len <= std.math.maxInt(u32));
        switch (o.kind) {
            .discard => {},
            .full => o.failed = true,
            .capture => {
                if (o.closed) return sh.brokePipe(o);
                if (o.stop_count != null) if (readerGone(o, bytes)) |room| {
                    try appendRaw(sh.gpa, &o.data, bytes[0..room]);
                    return sh.brokePipe(o);
                };
                // A writer that passed on a whole endless device never ends on its own.
                const drained = sh.endless and o.data.items.len + bytes.len >= 1 << 20;
                if (o.pipe and (drained or o.data.items.len + bytes.len > o.limit)) {
                    // The reader takes what the pipe holds, and the rest raises SIGPIPE.
                    // Unless the reader stops within the bound, as `head` does, the
                    // pipeline fails the run once the reader reads it all (`overflow`).
                    if (!drained and (o.stop_at orelse max_len) > o.limit) o.overflowed = true;
                    const room = o.limit -| o.data.items.len;
                    try appendRaw(sh.gpa, &o.data, bytes[0..@min(room, bytes.len)]);
                    if (sh.signal == 0) sh.signal = 13;
                    return;
                }
                if (o.data.items.len + bytes.len > 64 << 20) return error.Limit;
                try appendRaw(sh.gpa, &o.data, bytes);
            },
            .file => _ = (if (o.offset != null) sh.writeOffset(o, bytes) else sh.fileOp(
                .append,
                o.path,
                bytes,
            )) catch |e| switch (e) {
                error.OutOfMemory => return e,
                // The volume caps each file, so a write past the cap fails as EFBIG does
                // and the script goes on.
                error.Limit => {
                    o.failed = true;
                    o.reason = "File too large";
                },
                else => {
                    o.failed = true;
                    o.reason = ioMessage(e);
                },
            },
        }
    }

    /// The free tail of descriptor `fd`'s capture, `len` bytes long, which a utility fills
    /// and then commits with `outCommit`, so its output lands without a copy. Null when the
    /// write needs the checks of `write`: a file, a pipe past its limit, or a reader that
    /// stops early.
    pub fn outRoom(sh: *Shell, fd: u32, len: u32) Error!?[]u8 {
        assert(fd < max_fd);
        assert(len <= max_len);
        // A probe's output goes through `write`, which stops it.
        if (sh.probe) return null;
        const open = sh.env.fds[fd] orelse return null;
        if (open != .out) return null;
        const o = open.out;
        if (o.kind != .capture or o.stop_count != null or o.closed or sh.endless) return null;
        const end = o.data.items.len + len;
        if (end > 64 << 20 or (o.pipe and end > o.limit)) return null;
        if (len > 0) try growRaw(sh.gpa, &o.data, len);
        return o.data.unusedCapacitySlice()[0..len];
    }

    /// Adds the first `len` bytes of the tail that `outRoom` returned to the capture.
    pub fn outCommit(sh: *Shell, fd: u32, len: u32) void {
        assert(fd < max_fd);
        const o = sh.env.fds[fd].?.out;
        assert(o.data.items.len + len <= o.data.capacity);
        o.data.items.len += len;
    }

    /// The bytes of a write a pipe takes before it breaks, or null when it takes all. A
    /// reader that stops, as `head` does, reads in 8 KiB blocks and leaves when it has its
    /// part, and the pipe then holds 64 KiB more until the next write breaks it.
    fn readerGone(o: *Out, bytes: Bytes) ?u32 {
        assert(o.stop_count != null);
        assert(o.data.items.len <= std.math.maxInt(u32));
        const base: u32 = @intCast(o.data.items.len);
        const n = o.stop_count.?;
        if (o.stop_at == null and o.stop_bytes and base + bytes.len >= n) {
            o.stop_at = @intCast(n);
        } else if (o.stop_at == null and n == 0) {
            o.stop_at = 0;
        } else if (o.stop_at == null and !o.stop_bytes) {
            for (bytes, 0..) |c, i| if (c == '\n') {
                o.stop_lines += 1;
                if (o.stop_lines == n) {
                    o.stop_at = base + @as(u32, @intCast(i)) + 1;
                    break;
                }
            };
        }
        const at = o.stop_at orelse return null;
        const block: u64 = 8192;
        const read = (at + block - 1) / block * block;
        const limit = read + (64 << 10);
        if (base + bytes.len <= limit) return null;
        return @intCast(@min(bytes.len, limit -| base));
    }

    /// Breaks a pipe under a writer: SIGPIPE ends it, or a trap of the signal runs and the
    /// write fails with EPIPE, as it does when the signal is ignored.
    fn brokePipe(sh: *Shell, o: *Out) void {
        assert(o.kind == .capture);
        assert(o.pipe or o.stop_count != null);
        const trap = sh.env.traps[13];
        if (sh.ignores(13) or trap != null) {
            o.failed = true;
            o.reason = "Broken pipe";
        }
        if (sh.signal == 0) sh.signal = 13;
    }

    /// Runs `expr STRING : REGEX` and `expr match STRING REGEX`, as GNU expr matches a basic
    /// regular expression at the string's start: the first group's text, or else the length
    /// of the match. Null leaves other expressions to the utility.
    fn exprMatch(sh: *Shell, args: []const Bytes) Error!?u8 {
        assert(sh.frames.items.len <= max_frames);
        assert(args.len <= max_len);
        if (args.len != 3) return null;
        const keyword = std.mem.eql(u8, args[0], "match");
        if (!keyword and !std.mem.eql(u8, args[1], ":")) return null;
        const text = if (keyword) args[1] else args[0];
        const pattern = args[2];
        const a = sh.alloc();
        const anchored = if (std.mem.startsWith(u8, pattern, "^")) pattern else try std.mem.concat(
            a,
            u8,
            &.{ "^", pattern },
        );
        const re = regex.compile(a, try regex.fromBasic(a, anchored), false) catch return null;
        const spans = try regex.search(a, re, text);
        if (std.mem.find(u8, pattern, "\\(") != null) {
            const group: Bytes = if (spans) |g| if (g.len > 1 and g[1] != null)
                text[g[1].?.start..g[1].?.end]
            else
                "" else "";
            try sh.print(1, "{s}\n", .{group});
            return @intFromBool(group.len == 0);
        }
        const len: u32 = if (spans) |g| g[0].?.end - g[0].?.start else 0;
        try sh.print(1, "{d}\n", .{len});
        return @intFromBool(len == 0);
    }

    /// Moves the working directory of each shell state with a renamed directory that holds
    /// it, as each process's working directory follows its inode.
    pub fn followRename(sh: *Shell, from: Bytes, to: Bytes) Error!void {
        assert(from.len > 0);
        assert(to.len > 0);
        try movePhys(sh.gpa, &sh.env, from, to);
        for (sh.frames.items) |*f| switch (f.kind) {
            .subshell => |*x| try movePhys(sh.gpa, x.saved, from, to),
            .capture => |*x| if (!x.funsub) try movePhys(sh.gpa, x.saved, from, to),
            else => {},
        };
    }

    fn movePhys(gpa: Allocator, env: *Env, from: Bytes, to: Bytes) Error!void {
        assert(from.len > 0);
        assert(env.cwd.len > 0);
        const here = env.phys orelse env.cwd;
        if (!std.mem.startsWith(u8, here, from)) return;
        if (here.len > from.len and here[from.len] != '/') return;
        const moved = try std.mem.concat(gpa, u8, &.{ to, here[from.len..] });
        if (env.phys) |p| gpa.free(p);
        env.phys = moved;
    }

    /// Writes at a file's own offset. Another descriptor may have cut the file since, so a
    /// write past its end leaves a hole of zero bytes, as write(2) does.
    fn writeOffset(sh: *Shell, o: *Out, bytes: Bytes) Error!Bytes {
        assert(o.kind == .file);
        assert(o.offset != null);
        const off = o.offset.?;
        o.offset = off + bytes.len;
        const a = sh.alloc();
        const size: u64 = if (sh.stat(a, o.path)) |st| st.count else 0;
        if (size == off) return sh.fileOp(.append, o.path, bytes);
        const old = try sh.readPath(a, o.path);
        const at: u32 = @intCast(@min(off, old.len));
        const hole = try a.alloc(u8, @intCast(off -| old.len));
        @memset(hole, 0);
        const tail = old[@min(off + bytes.len, old.len)..];
        const new = try std.mem.concat(a, u8, &.{ old[0..at], hole, bytes, tail });
        return sh.fileOp(.put, o.path, new);
    }

    /// Writes through a `<>` descriptor that has read part of its file: the bytes replace
    /// the file's bytes at the shared offset, which moves past them, as one open file does.
    fn writeAt(sh: *Shell, o: *Out, in: *In, bytes: Bytes) Error!void {
        assert(in.pos < in.data.len);
        assert(o.kind == .file);
        const a = sh.alloc();
        const old = sh.readPath(a, o.path) catch in.data;
        const at = @min(in.pos, old.len);
        const tail = old[@min(at + bytes.len, old.len)..];
        const new = try std.mem.concat(a, u8, &.{ old[0..at], bytes, tail });
        _ = sh.fileOp(.put, o.path, new) catch |e| switch (e) {
            error.OutOfMemory, error.Limit => return e,
            else => {
                o.failed = true;
                o.reason = ioMessage(e);
            },
        };
        in.pos = @intCast(@min(at + bytes.len, in.data.len));
    }

    pub fn print(sh: *Shell, fd: u32, comptime fmt: []const u8, args: anytype) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const text = try sh.alloc().print(fmt, args);
        try sh.write(fd, text);
    }

    /// Writes an error in bash's form, `NAME: line N: MESSAGE`, to standard error.
    pub fn report(sh: *Shell, comptime fmt: []const u8, args: anytype) void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const a = sh.alloc();
        const message = a.print(fmt, args) catch return;
        const text = if (sh.env.options.interactive) a.print(
            "{s}: {s}\n",
            .{ sh.env.arg0, message },
        ) catch return else a.print(
            "{s}: line {d}: {s}\n",
            .{ sh.errorName(), sh.line, message },
        ) catch return;
        sh.write(2, text) catch {};
    }

    /// The name a non-interactive shell's error starts with: the file the running code came
    /// from, as bash's `get_name_for_error` takes `BASH_SOURCE[0]`, or else `$0`.
    fn errorName(sh: *Shell) Bytes {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.env.arg0.len <= max_len);
        const file = sh.currentFile();
        if (file.len == 0 or std.mem.eql(u8, file, sh.mainFile())) return sh.env.arg0;
        return file;
    }

    /// Writes a builtin's usage line, which bash's `builtin_usage` prints with no location.
    pub fn usage(sh: *Shell, comptime fmt: []const u8, args: anytype) void {
        assert(sh.frames.items.len <= max_frames);
        assert(fmt.len > 0);
        sh.print(2, fmt ++ "\n", args) catch {};
    }

    /// Writes a syntax error. `bash -c` names its source `-c` in the error.
    fn reportSyntax(sh: *Shell, kind: anytype, comptime fmt: []const u8, args: anytype) void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const a = sh.alloc();
        if (sh.env.options.interactive and kind == .source) {
            // A file an interactive shell sources reads without `interactive`, so bash's
            // parser_error names the file and the line.
            const message = a.print(fmt, args) catch return;
            const file = sh.currentFile();
            const line = .{ sh.env.arg0, file, sh.line, message };
            const text = a.print("{s}: {s}: line {d}: {s}\n", line);
            return sh.write(2, text catch return) catch {};
        }
        if (!(sh.env.mode_c and kind == .main) or sh.env.options.interactive) {
            return sh.report(fmt, args);
        }
        const message = a.print(fmt, args) catch return;
        const text = a.print("{s}: -c: line {d}: {s}\n", .{ sh.env.arg0, sh.line, message });
        sh.write(2, text catch return) catch {};
    }

    /// Reads standard input that a command consumes whole.
    pub fn takeInput(sh: *Shell) Bytes {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        if (sh.probe) sh.probed = true;
        const open = sh.env.fds[0] orelse return "";
        const in = switch (open) {
            .in => |i| i,
            .both => |b| b.in,
            .out => return "",
        };
        if (in.shared) jobs.view(in);
        const rest = in.data[@min(in.pos, in.data.len)..];
        in.pos = @intCast(in.data.len);
        return rest;
    }

    /// Returns the last `n` bytes standard input took, which the next reader reads.
    pub fn giveBack(sh: *Shell, n: u32) void {
        assert(sh.frames.items.len <= max_frames);
        const in = sh.input() orelse return;
        assert(n <= in.pos);
        in.pos -= n;
    }

    /// Takes at most `n` bytes of standard input and leaves the rest, as a reader that
    /// reads no more than it needs does.
    pub fn takeSome(sh: *Shell, n: u64) Bytes {
        const rest = sh.takeInput();
        const open = sh.env.fds[0] orelse return rest;
        const in = switch (open) {
            .in => |i| i,
            .both => |b| b.in,
            .out => return rest,
        };
        const keep: u32 = @intCast(@min(n, rest.len));
        in.pos -= @intCast(rest.len - keep);
        assert(in.pos <= in.data.len);
        assert(keep <= rest.len);
        return rest[0..keep];
    }

    /// Reports whether standard input comes from a pipe, a file or a here-document, as a
    /// tool that searches it when no path is named checks.
    pub fn stdinReadable(sh: *Shell) bool {
        assert(sh.frames.items.len <= max_frames);
        const in = sh.input() orelse return false;
        if (in.data.len > 0) assert(in.pos <= in.data.len);
        return in != sh.stdin or in.data.len > 0;
    }

    pub fn input(sh: *Shell) ?*In {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const open = sh.env.fds[0] orelse return null;
        const in = switch (open) {
            .in => |i| i,
            .both => |b| b.in,
            .out => return null,
        };
        if (in.shared) jobs.view(in);
        return in;
    }

    /// Returns an absolute, normalized path for `path` relative to the working directory.
    pub fn resolve(sh: *Shell, a: Allocator, path: Bytes) Error!Bytes {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const full = if (path.len > 0 and path[0] == '/')
            path
        else
            try std.mem.concat(a, u8, &.{ sh.env.phys orelse sh.env.cwd, "/", path });
        var parts: std.ArrayList(Bytes) = .empty;
        var it = std.mem.tokenizeScalar(u8, full, '/');
        while (it.next()) |part| {
            if (std.mem.eql(u8, part, ".")) continue;
            if (std.mem.eql(u8, part, "..")) {
                _ = parts.pop();
                continue;
            }
            try parts.append(a, part);
            assert(parts.items.len > 0);
        }
        const joined = try std.mem.join(a, "/", parts.items);
        const tmp = parts.items.len > 0 and std.mem.eql(u8, parts.items[0], "tmp");
        if (tmp and sh.tmp.len > 0) return std.mem.concat(a, u8, &.{ sh.tmp, joined[3..] });
        return std.mem.concat(a, u8, &.{ "/", joined });
    }

    /// Returns the path a resolved path names to the script: the directory standing for
    /// `/tmp` reads as `/tmp`.
    pub fn logical(sh: *Shell, path: Bytes) Error!Bytes {
        assert(path.len > 0);
        assert(sh.frames.items.len <= max_frames);
        if (sh.tmp.len == 0 or !std.mem.startsWith(u8, path, sh.tmp)) return path;
        const rest = path[sh.tmp.len..];
        if (rest.len > 0 and rest[0] != '/') return path;
        return std.mem.concat(sh.alloc(), u8, &.{ "/tmp", rest });
    }

    /// The shell's clock now, in nanoseconds since the epoch, without advancing it.
    pub fn clockNow(sh: *const Shell) i64 {
        assert(sh.frames.items.len <= max_frames);
        const now = if (sh.tree) |t| @max(sh.now, t.currentTime()) else sh.now;
        assert(now >= sh.now);
        return now;
    }

    /// Advances the clock for a write and returns the time the write stamps.
    pub fn tick(sh: *Shell) i64 {
        assert(sh.frames.items.len <= max_frames);
        const base = if (sh.tree) |t| @max(sh.now, t.currentTime()) else sh.now;
        sh.now = base +| tick_ns;
        assert(sh.now >= base);
        return sh.now;
    }

    /// Whether an operation changes the volume, so it stamps the clock.
    pub fn writes(op: files.Operation) bool {
        return switch (op) {
            .read, .text, .stat, .lstat, .list, .readlink, .glob, .scope => false,
            else => true,
        };
    }

    /// The entry a path names itself, a symbolic link rather than its target.
    pub fn lstat(sh: *Shell, a: Allocator, path: Bytes) ?files.Reply {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const tree = sh.tree orelse return null;
        const full = sh.resolve(a, path) catch return null;
        const fixed = [_]Bytes{ "/", "/dev", "/dev/null", "/dev/full", "/tmp", "/usr", "/bin" };
        const system = for (fixed ++ [_]Bytes{ "/usr/bin", "/etc", "/etc/passwd" }) |p| {
            if (std.mem.eql(u8, full, p)) break true;
        } else false;
        if (system or sh.systemUtility(full)) return sh.stat(a, full);
        return tree.apply(sh.access_(), .{ .op = .lstat, .path = full }) catch null;
    }

    fn access_(sh: *Shell) files.Access {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        var acc = sh.access;
        acc.cwd = sh.env.phys orelse sh.env.cwd;
        return acc;
    }

    /// Applies one volume operation to an absolute path. Returns the reply's data.
    pub fn fileOp(sh: *Shell, op: files.Operation, path: Bytes, data: Bytes) Error!Bytes {
        assert(sh.frames.items.len <= max_frames);
        const tree = sh.tree orelse return error.Denied;
        const full = try sh.resolve(sh.alloc(), path);
        var req: files.Request = .{ .op = op, .path = full, .a = data };
        if (writes(op)) req.time = sh.tick();
        // A new file takes 0666 or a new directory 0777 less the umask. The volume creates
        // them with 0644 and 0755, so only another umask changes the mode afterwards.
        const creates = op == .put or op == .append or op == .create or op == .mkdir;
        const fresh = creates and sh.env.umask != 0o022 and
            (tree.apply(sh.access_(), .{ .op = .lstat, .path = full }) catch null) == null;
        defer if (fresh) {
            const base: u32 = if (op == .mkdir) 0o777 else 0o666;
            const mode = base & ~sh.env.umask;
            _ = tree.apply(sh.access_(), .{ .op = .chmod, .path = full, .start = mode }) catch {};
        };
        if (op == .read) req.end = 64 << 20;
        if (op == .mkdir) req.whole = false;
        const reply = try tree.apply(sh.access_(), req);
        if (op == .put and reply.status == .conflict) {
            req.op = .overwrite;
            _ = try tree.apply(sh.access_(), req);
        }
        assert(reply.data.len <= 64 << 20);
        return reply.data;
    }

    /// The resolved path of `path` when it names a regular file in the volume, or null for
    /// any other path, including the devices, /proc and /etc/passwd that `readPath` serves.
    pub fn volumeFile(sh: *Shell, a: Allocator, path: Bytes) ?Bytes {
        assert(sh.frames.items.len <= max_frames);
        const tree = sh.tree orelse return null;
        const full = sh.volumePath(a, path) orelse return null;
        const reply = tree.apply(sh.access_(), .{ .op = .stat, .path = full }) catch return null;
        if (reply.meta.mode & files.mode_type != files.mode_file) return null;
        return full;
    }

    /// The resolved path of `path` when the volume serves it, or null for the devices, /proc
    /// and /etc/passwd that `readPath` serves. It asks the volume nothing.
    pub fn volumePath(sh: *Shell, a: Allocator, path: Bytes) ?Bytes {
        assert(sh.frames.items.len <= max_frames);
        assert(path.len <= max_len);
        const full = sh.resolve(a, path) catch return null;
        if (std.mem.startsWith(u8, full, "/dev/") or std.mem.startsWith(u8, full, "/proc/")) {
            return null;
        }
        if (std.mem.eql(u8, full, "/etc/passwd")) return null;
        return full;
    }

    /// Up to `len` bytes of the volume file `full` from `from`, fewer at its end. The bytes
    /// stay the volume's until the next volume request, so a reader in chunks touches no
    /// memory beyond one chunk.
    pub fn readRange(sh: *Shell, full: Bytes, from: u32, len: u32) Error!Bytes {
        assert(len > 0);
        assert(full.len > 0);
        const tree = sh.tree orelse return error.Denied;
        const req: files.Request = .{ .op = .read, .path = full, .start = from, .end = len };
        const reply = try tree.apply(sh.access_(), req);
        assert(reply.data.len <= len);
        return reply.data;
    }

    pub fn readFile(sh: *Shell, a: Allocator, path: Bytes) Error!Bytes {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const tree = sh.tree orelse return error.Denied;
        const full = try sh.resolve(sh.alloc(), path);
        // A file in several runs of pages is copied once, straight into `a`'s memory, and a
        // file in one run is borrowed and copied here. Raw memory skips the safe-mode fill.
        var sink: Sink = .{ .a = a };
        const into: files.Reserve = .{ .context = &sink, .allocate = Sink.allocate };
        const req: files.Request = .{
            .op = .read,
            .path = full,
            .end = 64 << 20,
            .output = .{ .reserve = &into },
        };
        const data = (try tree.apply(sh.access_(), req)).data;
        if (data.len == 0) return "";
        if (sink.buf) |buf| if (buf.ptr == data.ptr) return data;
        const raw = a.rawAlloc(data.len, .@"1", @returnAddress()) orelse return error.OutOfMemory;
        @memcpy(raw[0..data.len], data);
        return raw[0..data.len];
    }

    /// Takes the memory the volume copies a read into from an allocator, without a fill.
    const Sink = struct {
        a: Allocator,
        buf: ?[]u8 = null,

        fn allocate(context: *anyopaque, len: u32) callconv(.c) ?[*]u8 {
            const self: *Sink = @ptrCast(@alignCast(context));
            assert(self.buf == null);
            const raw = self.a.rawAlloc(len, .@"1", @returnAddress()) orelse return null;
            self.buf = raw[0..len];
            return raw;
        }
    };

    pub fn stat(sh: *Shell, a: Allocator, path: Bytes) ?files.Reply {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const tree = sh.tree orelse return null;
        const full = sh.resolve(a, path) catch return null;
        // The system directories exist outside the volume, as on the machine bash ran on.
        const system = [_]Bytes{ "/", "/dev", "/tmp", "/usr", "/bin", "/usr/bin", "/etc" };
        for (system) |dir| if (std.mem.eql(u8, full, dir)) {
            const sticky: u32 = if (std.mem.eql(u8, dir, "/tmp")) 0o1777 else 0o755;
            const mode = files.mode_directory | sticky;
            return .{ .whole = true, .meta = .{ .mode = mode, .nlink = 2 } };
        };
        // Each utility the shell provides is an executable file in /bin and /usr/bin.
        if (sh.systemUtility(full)) return .{ .meta = .{ .mode = 0o100755, .nlink = 1 } };
        if (std.mem.eql(u8, full, "/etc/passwd")) {
            return .{ .count = etc_passwd.len, .meta = .{ .mode = 0o100644, .nlink = 1 } };
        }
        if (std.mem.eql(u8, full, "/dev/null") or std.mem.eql(u8, full, "/dev/full")) return .{};
        var reply = tree.apply(sh.access_(), .{ .op = .stat, .path = full }) catch return null;
        // The directory that stands for `/tmp` shows /tmp's sticky mode.
        if (sh.tmp.len > 0 and std.mem.eql(u8, full, sh.tmp)) reply.meta.mode |= 0o1777;
        return reply;
    }

    /// Whether `full` names a utility the shell provides in /bin or /usr/bin.
    pub fn systemUtility(sh: *const Shell, full: Bytes) bool {
        assert(full.len <= max_len);
        assert(sh.hidden.len <= max_len);
        const base = for ([_]Bytes{ "/bin/", "/usr/bin/" }) |dir| {
            if (std.mem.startsWith(u8, full, dir)) break full[dir.len..];
        } else return false;
        if (base.len == 0 or std.mem.findScalar(u8, base, '/') != null) return false;
        return sh.provides(base);
    }

    pub fn exists(sh: *Shell, a: Allocator, path: Bytes) bool {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        return sh.stat(a, if (path.len == 0) "." else path) != null;
    }

    pub fn isDir(sh: *Shell, a: Allocator, path: Bytes) bool {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const reply = sh.stat(a, if (path.len == 0) "." else path) orelse return false;
        return reply.whole;
    }

    /// One name of a directory and its kind letter: `d` for a directory, `l` for a link, `p`
    /// for a FIFO and `f` otherwise.
    pub const Named = struct { name: Bytes, kind: u8 };

    /// Lists the names in a directory with their kinds, sorted, as a directory's entries
    /// report their types. A missing directory has none.
    pub fn listKinds(sh: *Shell, a: Allocator, dir: Bytes) Error![]const Named {
        assert(sh.frames.items.len <= max_frames);
        const tree = sh.tree orelse return &.{};
        const full = try sh.resolve(a, if (dir.len == 0) "." else dir);
        const r: files.Request = .{ .op = .list, .path = full, .whole = true };
        const reply = tree.apply(sh.access_(), r) catch return &.{};
        if (reply.count == 0) return &.{};
        const list = try a.alloc(Named, reply.count);
        var it = std.mem.splitScalar(u8, reply.data, 0);
        for (list) |*named| {
            const piece = it.next().?;
            assert(piece.len > 1);
            named.* = .{ .name = try a.dupe(u8, piece[1..]), .kind = piece[0] };
        }
        assert(it.next() == null);
        return list;
    }

    /// Lists the names in a directory, sorted. A missing directory has none.
    pub fn listDir(sh: *Shell, a: Allocator, dir: Bytes) Error![]const Bytes {
        assert(sh.frames.items.len <= max_frames);
        const tree = sh.tree orelse return &.{};
        const full = try sh.resolve(a, if (dir.len == 0) "." else dir);
        const reply = tree.apply(sh.access_(), .{ .op = .list, .path = full }) catch return &.{};
        var list: std.ArrayList(Bytes) = .empty;
        if (reply.count == 0) return &.{};
        var it = std.mem.splitScalar(u8, reply.data, 0);
        while (it.next()) |name| if (name.len > 0) try list.append(a, try a.dupe(u8, name));
        assert(list.items.len <= reply.count + 1);
        return list.items;
    }
    /// Returns a set scalar variable's value.
    pub fn scalar(sh: *Shell, name: Bytes) ?Bytes {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const v = sh.env.vars.get(name) orelse return null;
        if (v.attrs.unset) return null;
        return switch (v.value) {
            .scalar => |s| s,
            .indexed => |list| {
                if (list.items.len == 0 or list.items[0].key != 0) return null;
                return list.items[0].value;
            },
            .assoc => null,
        };
    }

    /// Follows namerefs from `name` to the variable it names, at most eight steps.
    pub fn target(sh: *Shell, name: Bytes) Bytes {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        return sh.resolveRef(name).name;
    }

    /// A variable a name refers to through namerefs, with the subscript of an element target.
    pub const Ref = struct {
        name: Bytes,
        key: ?Bytes = null,
        circular: bool = false,
        /// Whether the chain passes more namerefs than bash's NAMEREF_MAX.
        deep: bool = false,
        /// The variable `name` names, when the chain ends on one. It holds until the map's
        /// keys change.
        v: ?*vars.Var = null,
    };

    /// Reports a chain of namerefs that never reaches a variable.
    fn badRef(sh: *Shell, ref: Ref, name: Bytes) void {
        assert(ref.circular or ref.deep);
        assert(name.len > 0);
        if (ref.deep) return sh.report("warning: {s}: maximum nameref depth (8) exceeded", .{name});
        sh.report("warning: {s}: circular name reference", .{name});
    }

    /// Follows namerefs from `name`. A chain that returns to a name it passed is circular.
    pub fn resolveRef(sh: *Shell, name: Bytes) Ref {
        assert(sh.frames.items.len <= max_frames);
        var n = name;
        // Slots are read only up to `k`.
        var seen: [max_refs]Bytes = undefined;
        for (0..max_refs) |k| {
            seen[k] = n;
            const v = sh.env.vars.get(n) orelse return .{ .name = n };
            const plain = !v.attrs.nameref or v.value != .scalar or v.attrs.unset;
            if (plain) return .{ .name = n, .v = v };
            if (k >= max_nameref_depth) return .{ .name = n, .deep = true };
            const next = v.value.scalar;
            if (next.len == 0) return .{ .name = n, .v = v };
            for (seen[0 .. k + 1]) |old| {
                if (std.mem.eql(u8, old, next)) return .{ .name = n, .circular = true };
            }
            if (std.mem.findScalar(u8, next, '[')) |open| {
                if (next[next.len - 1] == ']' and open > 0) {
                    return .{ .name = next[0..open], .key = next[open + 1 .. next.len - 1] };
                }
            }
            n = next;
        }
        assert(n.len > 0);
        return .{ .name = n, .circular = true };
    }

    /// Expands a subscript read from a string at run time, such as a nameref's `A["K"]` or
    /// `printf -v 'A[$k]'`: quotes go and expansions run, as bash's expand_subscript_string.
    /// An indexed array's subscript stays raw for arithmetic, which expands it itself.
    pub fn subscriptKey(sh: *Shell, a: Allocator, name: Bytes, raw: Bytes) Error!Bytes {
        assert(sh.frames.items.len <= max_frames);
        assert(raw.len <= max_len);
        if (std.mem.findAny(u8, raw, "'\"$`\\") == null) return raw;
        const v = sh.env.vars.get(sh.resolveRef(name).name) orelse return raw;
        if (v.value != .assoc) return raw;
        return sh.runtimeString(a, raw, .string);
    }

    pub fn ifs(sh: *Shell) Bytes {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        if (sh.split_ifs) |v| return v;
        const v = sh.env.vars.get("IFS") orelse return " \t\n";
        if (v.attrs.unset) return " \t\n";
        return if (v.value == .scalar) v.value.scalar else " \t\n";
    }

    /// The separator `"$*"` joins with: IFS's first character, a space when unset.
    pub fn ifsJoin(sh: *Shell) Bytes {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const v = sh.env.vars.get("IFS") orelse return " ";
        if (v.attrs.unset or v.value != .scalar) return " ";
        const s = v.value.scalar;
        if (s.len == 0) return "";
        const n = std.unicode.utf8ByteSequenceLength(s[0]) catch 1;
        if (n > s.len or !std.unicode.utf8ValidateSlice(s[0..n])) return s[0..1];
        return s[0..n];
    }

    pub fn flags(sh: *Shell, a: Allocator) Error!Bytes {
        assert(sh.frames.items.len <= max_frames);
        const o = sh.env.options;
        var out: std.ArrayList(u8) = .empty;
        const table = [_]struct { on: bool, c: u8 }{
            .{ .on = o.allexport, .c = 'a' },  .{ .on = o.notify, .c = 'b' },
            .{ .on = o.errexit, .c = 'e' },    .{ .on = o.noglob, .c = 'f' },
            .{ .on = o.hashall, .c = 'h' },    .{ .on = o.interactive, .c = 'i' },
            .{ .on = o.keyword, .c = 'k' },    .{ .on = o.monitor, .c = 'm' },
            .{ .on = o.noexec, .c = 'n' },     .{ .on = o.privileged, .c = 'p' },
            .{ .on = o.restricted, .c = 'r' }, .{ .on = o.onecmd, .c = 't' },
            .{ .on = o.nounset, .c = 'u' },    .{ .on = o.verbose, .c = 'v' },
            .{ .on = o.xtrace, .c = 'x' },     .{ .on = o.braceexpand, .c = 'B' },
            .{ .on = o.noclobber, .c = 'C' },  .{ .on = o.errtrace, .c = 'E' },
            .{ .on = o.histexpand, .c = 'H' }, .{ .on = o.physical, .c = 'P' },
            .{ .on = o.functrace, .c = 'T' },
        };
        for (table) |t| if (t.on) try out.append(a, t.c);
        if (sh.env.mode_c) try out.append(a, 'c') else if (!sh.env.script) try out.append(a, 's');
        assert(out.items.len <= table.len + 1);
        return out.items;
    }

    fn elementList(a: Allocator, v: *const vars.Var) Error![]const Bytes {
        var list: std.ArrayList(Bytes) = .empty;
        const n = switch (v.value) {
            .scalar => 1,
            .indexed => |l| l.items.len,
            .assoc => |l| l.items.len,
        };
        try list.ensureTotalCapacityPrecise(a, n);
        switch (v.value) {
            .scalar => |s| if (!v.attrs.unset) try list.append(a, s),
            .indexed => |l| for (l.items) |e| try list.append(a, e.value),
            .assoc => |l| for (l.items) |p| try list.append(a, p.value),
        }
        return list.items;
    }

    /// Returns a variable's value for expansion, `key` selecting an element or all of them.
    pub fn lookupVar(sh: *Shell, a: Allocator, name: Bytes, key: ?Bytes) expand.Error!expand.Val {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const ref = sh.resolveRef(name);
        if (ref.circular or ref.deep) {
            sh.badRef(ref, name);
            return .{};
        }
        if (try sh.dynamic(a, ref.name, key orelse ref.key)) |v| return v;
        const n = ref.name;
        if (key == null) if (ref.key) |k| return sh.lookupVar(a, n, try sh.subscriptKey(a, n, k));
        const all = key != null and (std.mem.eql(u8, key.?, "@") or std.mem.eql(u8, key.?, "*"));
        // `${name[@]}` of a variable that does not exist expands to no words.
        const star = all and key.?[0] == '*';
        // A subscript on a nameref to an element names a variable called `arr[2][@]`.
        if (ref.key != null) return .{ .array = all, .star = star };
        // Nothing since `resolveRef` changed the map's keys.
        const v = ref.v orelse return .{ .array = all, .star = star };
        if (all) return .{
            .list = try elementList(a, v),
            .set = true,
            .array = true,
            .star = star,
        };
        if (v.attrs.unset and v.value == .scalar) return .{};
        const found: ?Bytes = switch (v.value) {
            .scalar => |s| blk: {
                if (key) |k| if (try sh.arith(a, k) != 0) break :blk null;
                break :blk s;
            },
            .indexed => |l| blk: {
                var at: i64 = if (key) |k| try sh.subscriptIndex(a, k) else 0;
                if (at < 0) at +%= vars.after(l.items);
                const slot = vars.elementSlot(l.items, at);
                break :blk if (slot.found) l.items[slot.at].value else null;
            },
            .assoc => |l| blk: {
                const k = key orelse "0";
                const i = vars.pairIndex(l.items, k) orelse break :blk null;
                break :blk l.items[i].value;
            },
        };
        const s = found orelse return .{};
        const list = try a.alloc(Bytes, 1);
        assert(list.len == 1);
        list[0] = s;
        return .{ .list = list, .set = true };
    }
    fn one(a: Allocator, s: Bytes) Error!expand.Val {
        assert(s.len <= max_len);
        const list = try a.alloc(Bytes, 1);
        assert(list.len == 1);
        list[0] = s;
        return .{ .list = list, .set = true };
    }

    /// BASH_ALIASES, the associative array of the aliases and their values.
    fn aliasValues(sh: *Shell, a: Allocator, key: ?Bytes) Error!expand.Val {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const k = key orelse "0";
        const all = std.mem.eql(u8, k, "@") or std.mem.eql(u8, k, "*");
        if (!all) return if (sh.env.aliases.get(k)) |v| try one(a, v) else .{};
        var list: std.ArrayList(Bytes) = .empty;
        var it = sh.env.aliases.valueIterator();
        while (it.next()) |v| try list.append(a, v.*);
        if (list.items.len == 0) return .{};
        return .{ .list = list.items, .set = true, .array = true, .star = k[0] == '*' };
    }

    /// Variables the shell computes when read. An empty stack expands as an empty array.
    fn dynamic(sh: *Shell, a: Allocator, name: Bytes, key: ?Bytes) expand.Error!?expand.Val {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        // Every dynamic name starts with a capital letter.
        if (name.len == 0 or name[0] < 'A' or name[0] > 'Z') return null;
        const eql = std.mem.eql;
        if (sh.env.vars.get(name)) |v| if (!v.attrs.unset and !eql(u8, name, "LINENO")) {
            const stack = eql(u8, name, "FUNCNAME") or eql(u8, name, "BASH_SOURCE") or
                eql(u8, name, "BASH_LINENO") or eql(u8, name, "BASH_ARGV") or
                eql(u8, name, "BASH_ARGC");
            if (!stack and !eql(u8, name, "PIPESTATUS") and !optionsVar(name)) return null;
        };
        if (eql(u8, name, "LINENO")) return try one(a, try a.print("{d}", .{sh.line}));
        if (eql(u8, name, "RANDOM")) {
            sh.random = sh.random *% 1103515245 +% 12345;
            return try one(a, try a.print("{d}", .{(sh.random >> 16) & 0x7fff}));
        }
        if (eql(u8, name, "SECONDS")) return try one(a, "0");
        if (eql(u8, name, "SHELLOPTS")) return try one(a, try builtins.shellopts(sh, a));
        if (eql(u8, name, "BASHOPTS")) return try one(a, try builtins.bashopts(sh, a));
        if (eql(u8, name, "BASH_ARGV0")) return try one(a, sh.env.arg0);
        if (eql(u8, name, "SRANDOM")) {
            sh.srandom ^= sh.srandom << 13;
            sh.srandom ^= sh.srandom >> 17;
            sh.srandom ^= sh.srandom << 5;
            return try one(a, try a.print("{d}", .{sh.srandom}));
        }
        if (eql(u8, name, "EPOCHSECONDS")) {
            return try one(a, try a.print("{d}", .{@divFloor(sh.clockNow(), std.time.ns_per_s)}));
        }
        if (eql(u8, name, "EPOCHREALTIME")) {
            const now = sh.clockNow();
            const us = @divFloor(@mod(now, std.time.ns_per_s), std.time.ns_per_us);
            const s = @divFloor(now, std.time.ns_per_s);
            return try one(a, try a.print("{d}.{d:0>6}", .{ s, @as(u64, @intCast(us)) }));
        }
        if (eql(u8, name, "BASHPID")) return try one(a, try a.print("{d}", .{sh.env.pid}));
        if (eql(u8, name, "HISTCMD")) {
            const n = sh.history.base + sh.history.lines.items.len - 1;
            return try one(a, try a.print("{d}", .{if (sh.env.options.history) n else 1}));
        }
        if (eql(u8, name, "BASH_SUBSHELL")) return try one(a, try a.print("{d}", .{sh.subshell}));
        if (eql(u8, name, "BASH_ALIASES")) return try sh.aliasValues(a, key);
        const list: []const Bytes = blk: {
            if (eql(u8, name, "FUNCNAME")) break :blk try sh.stackField(a, 'n');
            if (eql(u8, name, "BASH_SOURCE")) break :blk try sh.stackField(a, 's');
            if (eql(u8, name, "BASH_LINENO")) break :blk try sh.stackField(a, 'l');
            if (eql(u8, name, "BASH_ARGV")) break :blk try sh.argvStack(a, false);
            if (eql(u8, name, "BASH_ARGC")) break :blk try sh.argvStack(a, true);
            if (eql(u8, name, "GROUPS")) break :blk &.{"1000"};
            if (eql(u8, name, "PIPESTATUS")) break :blk try sh.pipeList(a);
            if (eql(u8, name, "DIRSTACK")) break :blk try dirstack.entries(sh, a);
            return null;
        };
        if (key) |k| {
            if (eql(u8, k, "@") or eql(u8, k, "*")) return .{
                .list = list,
                .set = list.len > 0,
                .array = true,
                .star = k[0] == '*',
            };
            if (list.len == 0) return .{};
            const index = try sh.arith(a, k);
            if (index < 0 or index >= list.len) return .{};
            return try one(a, list[@intCast(index)]);
        }
        if (list.len == 0) return .{};
        return try one(a, list[0]);
    }

    fn pipeList(sh: *Shell, a: Allocator) Error![]const Bytes {
        assert(sh.pipestatus.items.len <= max_len);
        var l: std.ArrayList(Bytes) = .empty;
        for (sh.pipestatus.items) |st| try l.append(a, try a.print("{d}", .{st}));
        assert(l.items.len == sh.pipestatus.items.len);
        return l.items;
    }

    /// Returns the call stack, innermost first, ending with the main program.
    pub fn callStack(sh: *Shell, a: Allocator) Error![]const StackEntry {
        assert(sh.frames.items.len <= max_frames);
        var l: std.ArrayList(StackEntry) = .empty;
        var k = sh.frames.items.len;
        while (k > 0) {
            k -= 1;
            switch (sh.frames.items[k].kind) {
                .call => |c| if (!c.hidden) {
                    try l.append(a, .{ .name = c.name, .file = c.file, .line = c.line });
                    assert(l.items.len > 0);
                },
                .program => |p| if (p.kind == .source) {
                    try l.append(a, .{ .name = "source", .file = p.file, .line = p.line });
                },
                else => {},
            }
        }
        try l.append(a, .{ .name = "main", .file = sh.mainFile(), .line = 0 });
        assert(l.items.len > 0);
        return l.items;
    }

    fn mainFile(sh: *Shell) Bytes {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        // A non-interactive shell names its functions' file `$0` (make_cmd.c,
        // make_function_def), and an interactive one `main`.
        return if (sh.env.script or !sh.env.options.interactive) sh.env.arg0 else "main";
    }

    /// Returns the file that the innermost function or sourced file came from.
    pub fn currentFile(sh: *Shell) Bytes {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        var k = sh.frames.items.len;
        while (k > 0) {
            k -= 1;
            switch (sh.frames.items[k].kind) {
                .call => |c| if (!c.hidden) return c.file,
                .program => |p| if (p.kind == .source) return p.file,
                else => {},
            }
        }
        return sh.mainFile();
    }

    /// Returns one field of the visible call stack, as FUNCNAME, BASH_SOURCE or BASH_LINENO.
    fn stackField(sh: *Shell, a: Allocator, field: u8) Error![]const Bytes {
        assert(sh.frames.items.len <= max_frames);
        const stack = try sh.callStack(a);
        // FUNCNAME stays empty outside functions, even in a sourced file (variables.c).
        const calls = for (stack) |e| {
            if (!std.mem.eql(u8, e.name, "source") and !std.mem.eql(u8, e.name, "main")) break true;
        } else false;
        if (field == 'n' and !calls) return &.{};
        var n = stack.len;
        if (n == 1 or !sh.env.script) n -= 1;
        const list = try a.alloc(Bytes, n);
        for (stack[0..n], list) |e, *o| o.* = switch (field) {
            'n' => e.name,
            's' => e.file,
            else => try a.print("{d}", .{e.line}),
        };
        assert(list.len == n);
        return list;
    }

    /// Returns BASH_ARGV, or BASH_ARGC when `counts`, innermost frame first. A sourced file
    /// pushes its name, and a function pushes its arguments under `extdebug`. The main
    /// shell's arguments come last once either happened. bash's `push_args` and evalfile.c.
    fn argvStack(sh: *Shell, a: Allocator, counts: bool) Error![]const Bytes {
        assert(sh.frames.items.len <= max_frames);
        const debugging = builtins.shoptGet(sh, "extdebug");
        var out: std.ArrayList(Bytes) = .empty;
        var cur: []const []u8 = sh.env.positional.items;
        var pushed = debugging;
        var k = sh.frames.items.len;
        while (k > 0) {
            k -= 1;
            switch (sh.frames.items[k].kind) {
                .call => |c| {
                    if (debugging and !c.hidden) try pushArgs(a, &out, cur, counts);
                    cur = c.positional.items;
                },
                .program => |p| if (p.kind == .source) {
                    pushed = true;
                    try out.append(a, if (counts) "1" else p.file);
                },
                else => {},
            }
        }
        if (pushed) try pushArgs(a, &out, cur, counts);
        assert(out.items.len <= sh.frames.items.len + 1 or !counts);
        return out.items;
    }

    fn pushArgs(
        a: Allocator,
        out: *std.ArrayList(Bytes),
        args: []const []u8,
        counts: bool,
    ) Error!void {
        assert(args.len <= max_len);
        const before = out.items.len;
        if (counts) return out.append(a, try a.print("{d}", .{args.len}));
        var i = args.len;
        while (i > 0) {
            i -= 1;
            try out.append(a, args[i]);
        }
        assert(out.items.len == before + args.len);
    }

    fn arithGet(ctx: *anyopaque, name: Bytes, key: arithmetic.Key) arithmetic.Error!?Bytes {
        assert(name.len <= max_len);
        const sh: *Shell = @ptrCast(@alignCast(ctx));
        const a = sh.alloc();
        const k: ?Bytes = switch (key) {
            .none => null,
            .index => |i| a.print("{d}", .{i}) catch return error.OutOfMemory,
            // An associative key loses its quotes, as `A['x']` names the key x.
            .text => |t| syntax.unquote(a, t) catch return error.OutOfMemory,
        };
        const v = sh.lookupVar(a, name, k) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Arith,
        };
        if (!v.set or v.list.len == 0) {
            if (!sh.env.options.nounset) return null;
            sh.report("{s}: unbound variable", .{name});
            sh.arith_unbound = true;
            return error.Arith;
        }
        return v.list[0];
    }

    fn arithSet(
        ctx: *anyopaque,
        name: Bytes,
        key: arithmetic.Key,
        value: i64,
    ) arithmetic.Error!void {
        assert(name.len <= max_len);
        const sh: *Shell = @ptrCast(@alignCast(ctx));
        const a = sh.alloc();
        const text = a.print("{d}", .{value}) catch return error.OutOfMemory;
        const k: ?Bytes = switch (key) {
            .none => null,
            .index => |i| a.print("{d}", .{i}) catch return error.OutOfMemory,
            // An associative key loses its quotes, as `A['x']` names the key x.
            .text => |t| syntax.unquote(a, t) catch return error.OutOfMemory,
        };
        sh.setVar(name, .{ .key = k, .value = text }) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Arith,
        };
    }

    fn arithAssoc(ctx: *anyopaque, name: Bytes) bool {
        assert(name.len <= max_len);
        const sh: *Shell = @ptrCast(@alignCast(ctx));
        const v = sh.env.vars.get(sh.target(name)) orelse return false;
        return v.value == .assoc;
    }

    fn arithExpand(ctx: *anyopaque, raw: Bytes) arithmetic.Error!Bytes {
        assert(raw.len <= max_len);
        const sh: *Shell = @ptrCast(@alignCast(ctx));
        assert(sh.frames.items.len <= max_frames);
        return sh.runtimeString(sh.alloc(), raw, .arith) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Limit => error.Limit,
            else => error.Arith,
        };
    }

    /// Evaluates an indexed array's subscript read from a string at run time, which
    /// expands before it evaluates, as bash's array_expand_index does.
    pub fn subscriptIndex(sh: *Shell, a: Allocator, key: Bytes) expand.Error!i64 {
        assert(sh.frames.items.len <= max_frames);
        assert(key.len <= max_len);
        // Expansion removes the quotes of a subscript too, as bash's expand_arith_string does.
        // A quote left open stays for arithmetic to refuse.
        const open = std.mem.countScalar(u8, key, '"') % 2 != 0 or
            std.mem.countScalar(u8, key, '\'') % 2 != 0;
        if (open or std.mem.findAny(u8, key, "$`\"'\\") == null) return sh.arith(a, key);
        return sh.arith(a, try sh.runtimeString(a, key, .arith));
    }

    /// Evaluates arithmetic. A failure reports bash's message and discards the command.
    pub fn arith(sh: *Shell, a: Allocator, text: Bytes) expand.Error!i64 {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const env: arithmetic.Env = .{
            .context = sh,
            .get = arithGet,
            .set = arithSet,
            .assoc = arithAssoc,
            .expand = arithExpand,
        };
        sh.arith_cache.gpa = sh.gpa;
        var m: arithmetic.Machine = .{ .arena = a, .env = env, .cache = &sh.arith_cache };
        const expr = std.mem.trimStart(u8, text, " \t\n");
        assert(expr.len <= text.len);
        const label = sh.arith_label;
        sh.arith_label = "";
        return m.eval(expr) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Limit => error.Limit,
            error.Arith => {
                const f = m.failure;
                if (sh.arith_unbound) {
                    sh.arith_unbound = false;
                    return error.Fatal;
                }
                if (f.message.len == 0) return error.Expansion;
                const sep = if (label.len > 0) ": " else "";
                sh.report("{s}{s}{s}: {s} (error token is \"{s}\")", .{
                    label, sep, f.expr, f.message, f.token,
                });
                return error.Discard;
            },
        };
    }
    pub const SetOptions = struct {
        key: ?Bytes = null,
        value: Bytes,
        append: bool = false,
        /// Whether a nameref itself receives the value instead of the variable it names.
        direct: bool = false,
        /// `getopts` binds OPTIND, which leaves its scanner as it stands.
        getopts: bool = false,
    };
    pub const SetError = Error;

    fn current(sh: *Shell, a: Allocator, name: Bytes, key: ?Bytes) expand.Error!Bytes {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const v = try sh.lookupVar(a, name, key);
        return if (v.list.len > 0) v.list[0] else "";
    }

    /// Assigns a value, applying the variable's attributes. A readonly variable fails.
    pub fn setVar(sh: *Shell, name: Bytes, options_: SetOptions) SetError!void {
        assert(sh.frames.items.len <= max_frames);
        const a = sh.alloc();
        var options = options_;
        const ref: Ref = if (options.direct) .{ .name = name } else sh.resolveRef(name);
        if (ref.circular or ref.deep) {
            sh.badRef(ref, name);
            return error.Readonly;
        }
        if (options.key == null) if (ref.key) |k| {
            options.key = try sh.subscriptKey(a, ref.name, k);
        };
        const n = ref.name;
        assert(n.len > 0);
        if (optionsVar(n)) {
            sh.report("{s}: readonly variable", .{n});
            return error.Readonly;
        }
        // One lookup serves the checks below, before any arithmetic can change the map.
        const found = sh.env.vars.get(n);
        if (found) |old| if (old.attrs.readonly) {
            sh.report("{s}: readonly variable", .{n});
            return error.Readonly;
        };
        if (std.mem.eql(u8, n, "PATH")) sh.env.hashed.clear(sh.gpa);
        var value = options.value;
        const attrs: vars.Attrs = if (found) |old| old.attrs else .{};
        const assoc = attrs.assoc or (if (found) |old| old.value == .assoc else false);
        // `a[i++]+=x` reads and writes one element, so its subscript runs once.
        if (options.append and !assoc) if (options.key) |k| {
            if (!std.mem.eql(u8, k, "@") and !std.mem.eql(u8, k, "*")) {
                options.key = try a.print("{d}", .{try sh.arith(a, k)});
            }
        };
        if (attrs.integer) {
            var number = try sh.arith(a, value);
            if (options.append) number +%= try sh.arith(a, try sh.current(a, n, options.key));
            value = try a.print("{d}", .{number});
        } else if (options.append) {
            const cur = try sh.current(a, n, options.key);
            if (try sh.appendInPlace(n, cur, value, attrs, options.key)) return;
            value = try std.mem.concat(a, u8, &.{ cur, value });
        }
        if (attrs.upper or attrs.lower or attrs.capitalize) {
            const copy = try a.dupe(u8, value);
            assert(copy.len == value.len);
            for (copy, 0..) |*c, i| {
                const up = attrs.upper or (attrs.capitalize and i == 0);
                c.* = if (up) std.ascii.toUpper(c.*) else std.ascii.toLower(c.*);
            }
            value = copy;
        }
        // Without arithmetic since the lookup above, its entry still holds.
        const kept = if (attrs.integer or options.append) null else found;
        const v = kept orelse try sh.env.vars.ensure(n);
        // bash's allexport marks a variable that a name assigns, never through an element.
        if (sh.env.options.allexport and options.key == null) v.attrs.exported = true;
        if (!options.getopts and std.mem.eql(u8, n, "OPTIND")) sh.env.getopt.reset(value);
        if (options.key) |k| return sh.setElement(v, n, k, value);
        switch (v.value) {
            .indexed => try sh.env.vars.setIndex(v, 0, value),
            .assoc => try sh.env.vars.setKey(v, "0", value),
            .scalar => try sh.env.vars.setScalar(v, value),
        }
        // bash's sv_histsize stifles the list and truncates the file as each changes.
        if (std.mem.eql(u8, n, "HISTSIZE")) history.trim(sh);
        if (std.mem.eql(u8, n, "HISTFILESIZE")) history.sizeFile(sh) catch {};
    }

    /// Appends `value` to a plain scalar whose stored text is `cur`, growing its buffer in
    /// place, so `s+=x` in a loop copies each byte about once instead of the whole value.
    /// Returns false when the slow path must run: attributes, specials or an alias of `cur`.
    fn appendInPlace(
        sh: *Shell,
        n: Bytes,
        cur: Bytes,
        value: Bytes,
        attrs: vars.Attrs,
        key: ?Bytes,
    ) SetError!bool {
        assert(n.len > 0);
        assert(value.len <= max_len);
        if (key != null or attrs.upper or attrs.lower or attrs.capitalize) return false;
        if (sh.env.options.allexport and !attrs.exported) return false;
        const special = std.mem.eql(u8, n, "OPTIND") or std.mem.eql(u8, n, "HISTSIZE") or
            std.mem.eql(u8, n, "HISTFILESIZE");
        if (special) return false;
        const v = sh.env.vars.get(n) orelse return false;
        if (v.value != .scalar or v.attrs.unset) return false;
        const old = v.value.scalar;
        // A value that `dynamic` computed, or one that reads the variable itself.
        if (cur.ptr != old.ptr or cur.len != old.len) return false;
        const lo = @intFromPtr(old.ptr);
        const at = @intFromPtr(value.ptr);
        if (value.len > 0 and at < lo + old.len and lo < at + value.len) return false;
        try sh.env.vars.appendScalar(v, value);
        return true;
    }

    fn setElement(sh: *Shell, v: *vars.Var, name: Bytes, key: Bytes, value: Bytes) SetError!void {
        assert(sh.frames.items.len <= max_frames);
        if (v.value == .assoc or v.attrs.assoc) return sh.env.vars.setKey(v, key, value);
        var index = try sh.arith(sh.alloc(), key);
        if (index < 0) {
            if (v.value == .indexed) index +%= vars.after(v.value.indexed.items);
            if (index < 0) {
                sh.report("{s}[{s}]: bad array subscript", .{ name, key });
                return error.Expansion;
            }
        }
        try sh.env.vars.setIndex(v, index, value);
        assert(v.value == .indexed);
    }

    pub fn assignKey(sh: *Shell, name: Bytes, key: ?Bytes, value: Bytes) expand.Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        sh.setVar(name, .{ .key = key, .value = value }) catch |e| return switch (e) {
            error.Readonly => error.Expansion,
            else => |x| x,
        };
    }

    /// Returns the subscripts of an array, as `${!a[@]}` expands them.
    pub fn keys(sh: *Shell, a: Allocator, name: Bytes, star: bool) expand.Error!expand.Val {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        var list: std.ArrayList(Bytes) = .empty;
        const ref = sh.resolveRef(name);
        // A nameref to an element names a variable called `arr[2]`, which has no keys.
        const found = if (ref.key == null) sh.env.vars.get(ref.name) else null;
        const v = found orelse return .{
            .array = true,
            .star = star,
            .set = true,
        };
        switch (v.value) {
            .scalar => if (!v.attrs.unset) try list.append(a, "0"),
            .indexed => |l| for (l.items) |e| try list.append(a, try a.print("{d}", .{e.key})),
            .assoc => |l| for (l.items) |p| try list.append(a, p.key),
        }
        return .{ .list = list.items, .set = true, .array = true, .star = star, .null_join = " " };
    }

    fn lessThan(_: void, x: Bytes, y: Bytes) bool {
        assert(x.len <= max_len);
        assert(y.len <= max_len);
        return std.mem.lessThan(u8, x, y);
    }

    /// Returns the names of set variables that start with `prefix`, sorted.
    pub fn names(sh: *Shell, a: Allocator, prefix: Bytes, star: bool) expand.Error!expand.Val {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        var list: std.ArrayList(Bytes) = .empty;
        var it = sh.env.vars.map.iterator();
        while (it.next()) |e| {
            if (!std.mem.startsWith(u8, e.key_ptr.*, prefix)) continue;
            if (e.value_ptr.attrs.unset and e.value_ptr.value == .scalar) continue;
            try list.append(a, e.key_ptr.*);
        }
        std.mem.sort(Bytes, list.items, {}, lessThan);
        return .{ .list = list.items, .set = true, .array = true, .star = star, .null_join = "" };
    }

    /// The attribute letters `declare` prints, in its order.
    pub fn attrLetters(a: Allocator, v: *const vars.Var) Error!Bytes {
        var o: std.ArrayList(u8) = .empty;
        const at = v.attrs;
        if (v.value == .indexed) try o.append(a, 'a');
        if (v.value == .assoc) try o.append(a, 'A');
        const table = [_]struct { on: bool, c: u8 }{
            .{ .on = at.integer, .c = 'i' },    .{ .on = at.lower, .c = 'l' },
            .{ .on = at.nameref, .c = 'n' },    .{ .on = at.readonly, .c = 'r' },
            .{ .on = at.trace, .c = 't' },      .{ .on = at.upper, .c = 'u' },
            .{ .on = at.capitalize, .c = 'c' }, .{ .on = at.exported, .c = 'x' },
        };
        for (table) |t| if (t.on) try o.append(a, t.c);
        assert(o.items.len <= table.len + 2);
        return o.items;
    }

    /// Expands `${x@a}`, `${x@A}`, `${x@K}` and `${x@k}`.
    pub fn describe(
        sh: *Shell,
        a: Allocator,
        name: Bytes,
        letter: u8,
        val: expand.Val,
    ) expand.Error!expand.Val {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const real = sh.target(name);
        const v = sh.env.vars.get(real) orelse return if (letter == 'a') one(a, "") else .{};
        if (letter == 'a' and val.array) {
            // `${a[@]@a}` repeats the attributes once for each element.
            const letters = try attrLetters(a, v);
            const list = try a.alloc(Bytes, val.list.len);
            for (list) |*item| item.* = letters;
            return .{ .list = list, .set = true, .array = true, .star = val.star };
        }
        if (letter == 'a') return one(a, try attrLetters(a, v));
        // Without `[@]` or `[*]` each form describes the one value the name expands to.
        if (!val.array) {
            const value = if (val.list.len > 0) try expand.quote(a, val.list[0]) else null;
            if (letter != 'A') return if (value) |q| one(a, q) else .{};
            const attrs = try attrLetters(a, v);
            if (attrs.len == 0 and value != null) {
                return one(a, try a.print("{s}={s}", .{ real, value.? }));
            }
            const letters = if (attrs.len == 0) "-" else attrs;
            if (value) |q| {
                return one(a, try a.print("declare -{s} {s}={s}", .{ letters, real, q }));
            }
            return one(a, try a.print("declare -{s} {s}", .{ letters, real }));
        }
        if (letter == 'A') return one(a, try builtins.declaration(sh, a, real, v));
        return sh.keyValues(a, v, letter, val);
    }

    /// The keys and values `@K` and `@k` expand an array to. `@K` joins them, with each
    /// value in double quotes, and an associative array's text ends in a space.
    fn keyValues(
        sh: *Shell,
        a: Allocator,
        v: *const vars.Var,
        letter: u8,
        val: expand.Val,
    ) expand.Error!expand.Val {
        assert(sh.frames.items.len <= max_frames);
        assert(letter == 'K' or letter == 'k');
        var list: std.ArrayList(Bytes) = .empty;
        switch (v.value) {
            .scalar => |text| if (!v.attrs.unset) {
                try list.append(a, "0");
                try list.append(a, if (letter == 'K') try dquote(a, text) else text);
            },
            .indexed => |l| for (l.items) |e| {
                try list.append(a, try a.print("{d}", .{e.key}));
                assert(list.items.len > 0);
                try list.append(a, if (letter == 'K') try dquote(a, e.value) else e.value);
            },
            .assoc => |l| for (l.items) |p| {
                try list.append(a, p.key);
                try list.append(a, if (letter == 'K') try dquote(a, p.value) else p.value);
            },
        }
        if (letter == 'k') {
            return .{ .list = list.items, .set = true, .array = true, .star = val.star };
        }
        const joined = try std.mem.join(a, " ", list.items);
        const tail: Bytes = if (v.value == .assoc and list.items.len > 0) " " else "";
        return one(a, try std.mem.concat(a, u8, &.{ joined, tail }));
    }
    pub fn push(sh: *Shell, kind: FrameKind) Error!void {
        assert(sh.frames.items.len <= max_frames);
        if (sh.frames.items.len >= max_frames) {
            sh.report("maximum nesting level exceeded ({d})", .{max_frames});
            return error.Limit;
        }
        const mark: u32 = @intCast(sh.temp.end_index);
        try sh.frames.append(sh.gpa, .{ .mark = mark, .cond = sh.cond, .kind = kind });
        assert(sh.frames.items.len > 0);
    }

    fn topFrame(sh: *Shell) *Frame {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.frames.items.len > 0);
        return &sh.frames.items[sh.frames.items.len - 1];
    }

    /// Ends the top frame: restores what it changed and releases its scratch.
    pub fn pop(sh: *Shell) void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        var f = sh.frames.pop().?;
        var captured: ?[]u8 = null;
        switch (f.kind) {
            .program => |*p| {
                // A trap leaves PIPESTATUS as it found it, as bash's run_trap restores it.
                if (p.kind == .trap) {
                    sh.pipestatus.clearRetainingCapacity();
                    sh.pipestatus.appendSlice(sh.gpa, p.pipestatus) catch {};
                    sh.gpa.free(p.pipestatus);
                }
                p.parser.release();
                sh.gpa.destroy(p.parser);
                p.arena.deinit();
                sh.gpa.destroy(p.arena);
                p.scratch.deinit();
                sh.gpa.destroy(p.scratch);
                if (p.debug) sh.debug_status = sh.status;
                // A trap keeps $? as it found it, also when it leaves a loop with `break`.
                const looping = if (sh.unwind) |u| u.kind == .brk or u.kind == .cont else false;
                if (p.kind == .trap and (sh.unwind == null or looping)) sh.status = p.status;
                if (p.kind == .trap) sh.trap_depth -= 1;
                if (p.err) sh.in_err = false;
                if (p.ret) sh.in_return = false;
                if (p.underscore) |last| sh.setPlain("_", last) catch {};
                if (p.debug) sh.in_debug = false;
                if (p.kind == .main and sh.topLevel()) {
                    history.save(sh, builtins.shoptGet(sh, "histappend")) catch {};
                }
            },
            .list => {},
            .pipeline => |*p| {
                // A last command that an error or `break` left early still reads from the input.
                if (p.saved) |fds| @memcpy(sh.env.fds[0..3], &fds);
                // The input can be a stage's pipe, which `dropStages` frees.
                if (p.out) |o| sh.freeOut(o);
                if (p.input) |i| sh.freeIn(i);
                // A pipeline that ends early ends the stages that still run with it.
                for (p.stages.items) |st| if (st.pid != 0) jobs.killStage(sh, st.pid);
                sh.dropStages(p);
            },
            .exec => |*x| {
                // PIPESTATUS holds the status of the last simple command, which a pipeline
                // replaces with its list when it ends.
                const kind = x.cmd.kind;
                // A subshell reports one status, its process's, as bash's waitchld records it.
                const single = kind == .simple or kind == .arith or kind == .cond or
                    kind == .subshell;
                if (single and sh.unwind == null) {
                    sh.pipestatus.clearRetainingCapacity();
                    sh.pipestatus.append(sh.gpa, sh.status) catch {};
                }
                sh.leaveExec(x);
                for (x.outsubs.items) |o| sh.spawnOutSub(o);
                if (x.last) |last| sh.bindLast(last);
                if (sh.timeout_count > 0 and
                    sh.timeouts[sh.timeout_count - 1].frame == sh.frames.items.len) sh.endTimeout();
            },
            .call => |*c| sh.leaveCall(c),
            .capture => |*c| {
                captured = sh.endCapture(c);
                const comsub = !c.funsub and !c.psub and c.coproc == null;
                if (comsub and !jobs.quiet(sh)) jobs.takePending(sh, false);
            },
            .subshell => |s| {
                if (s.uncounted) sh.subshell += 1;
                if (s.loops) |n| sh.loops = n;
                if (s.level) |n| sh.subshell = n;
                sh.restore(s.saved);
                // A nested shell counted as a child when the command started.
                if (!s.fresh) sh.childEnded();
            },
        }
        sh.cond = f.cond;
        sh.temp.end_index = f.mark;
        if (f.kind == .capture) sh.deliver(f.kind.capture, captured);
    }

    /// Puts back the caller's positional parameters, loop depth and traps as a call ends.
    fn leaveCall(sh: *Shell, c: *Call) void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        sh.env.vars.leave();
        for (sh.env.positional.items) |s| sh.gpa.free(s);
        sh.env.positional.deinit(sh.gpa);
        sh.env.positional = c.positional;
        sh.loops = c.loops;
        // bash restores the ERR and RETURN traps only when the function set none
        // (`uw_maybe_set_error_trap` and `uw_maybe_set_return_trap`).
        for ([_]u32{ trap_err, trap_return }, [_]?[]u8{ c.err_trap, c.return_trap }) |k, saved| {
            const t = saved orelse continue;
            if (sh.env.traps[k] != null) sh.gpa.free(t);
            if (sh.env.traps[k] == null) sh.env.traps[k] = t;
        }
    }

    /// Ends a substitution's capture and returns what it yields: the output, or REPLY for
    /// `${| cmd; }`. A `${ cmd; }` leaves its scope, and a subshell's state returns.
    fn endCapture(sh: *Shell, c: *Capture) ?[]u8 {
        assert(sh.frames.items.len <= max_frames);
        assert(c.requester <= max_frames);
        var captured = ownRaw(sh.gpa, &c.out.data) catch null;
        sh.gpa.destroy(c.out);
        if (!c.funsub) {
            sh.restore(c.saved);
            sh.childEnded();
            return captured;
        }
        // A `${ cmd; }` box only names the shell's own state, which stays in place.
        sh.gpa.destroy(c.saved);
        if (c.reply) {
            if (captured) |old| sh.gpa.free(old);
            captured = sh.gpa.dupe(u8, sh.scalar("REPLY") orelse "") catch null;
        }
        sh.env.vars.leave();
        if (!c.reply) sh.env.fds[1] = c.fd1;
        return captured;
    }

    /// Ends the innermost `timeout`. A command it stopped ends with 124, or with the signal's
    /// status for KILL and --preserve-status, as GNU timeout exits.
    fn endTimeout(sh: *Shell) void {
        assert(sh.timeout_count > 0);
        sh.timeout_count -= 1;
        const t = sh.timeouts[sh.timeout_count];
        if (!t.fired) return;
        sh.status = if (t.preserve or t.sig == 9) 128 + t.sig else 124;
        assert(sh.status >= 124);
    }

    fn deliver(sh: *Shell, c: Capture, captured: ?[]u8) void {
        assert(sh.frames.items.len <= max_frames);
        const data = captured orelse return;
        if (c.psub) return sh.deliverProcess(c, data);
        if (c.coproc) |name| return sh.deliverCoproc(name, data);
        defer sh.gpa.free(data);
        var copy = sh.alloc().dupe(u8, data) catch return;
        if (std.mem.findScalar(u8, copy, 0) != null) {
            // bash drops NUL bytes from a command substitution's output and warns once.
            sh.report("warning: command substitution: ignored null byte in input", .{});
            var n: u32 = 0;
            for (copy) |b| if (b != 0) {
                copy[n] = b;
                n += 1;
            };
            copy = copy[0..n];
        }
        assert(c.requester < sh.frames.items.len);
        const x = &sh.frames.items[c.requester].kind.exec;
        x.subs.append(sh.alloc(), .{ .at = c.at, .text = copy, .src = c.src }) catch return;
    }

    /// A process substitution's output becomes a descriptor that `/dev/fd/N` names.
    fn deliverProcess(sh: *Shell, c: Capture, data: []u8) void {
        assert(sh.frames.items.len <= max_frames);
        var fd: u32 = 63;
        while (fd > 10 and sh.env.fds[fd] != null) fd -= 1;
        const in = sh.gpa.create(In) catch return sh.gpa.free(data);
        in.* = .{ .data = data, .pipe = true };
        sh.persist.append(sh.gpa, .{ .in = in }) catch {
            sh.gpa.destroy(in);
            return sh.gpa.free(data);
        };
        sh.env.fds[fd] = .{ .in = in };
        const name = sh.alloc().print("/dev/fd/{d}", .{fd}) catch return;
        const x = &sh.frames.items[c.requester].kind.exec;
        x.subs.append(sh.alloc(), .{ .at = c.at, .text = name, .src = c.src }) catch return;
        assert(fd < max_fd);
    }

    /// Runs a coprocess to its end, as the shell has no concurrent processes. Its output
    /// becomes the descriptor in `NAME[0]`, and `NAME[1]` takes input that nothing reads.
    fn startCoproc(sh: *Shell, index: u32, cmd: *const syntax.Command) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(cmd.coproc != null);
        if (sh.kernel != null) {
            const l = &sh.frames.items[index].kind.list;
            l.running = false;
            if (l.exempt) sh.cond -= 1;
            l.i = l.end;
            return jobs.coproc(sh, cmd);
        }
        const o = try sh.gpa.create(Out);
        o.* = .{ .kind = .capture };
        const saved = sh.enterSubshell() catch |e| {
            sh.gpa.destroy(o);
            return e;
        };
        sh.push(.{ .capture = .{
            .out = o,
            .at = 0,
            .requester = @intCast(index),
            .saved = saved,
            .coproc = cmd.coproc,
        } }) catch |e| {
            sh.restore(saved);
            sh.gpa.destroy(o);
            return e;
        };
        sh.env.fds[1] = .{ .out = o };
        sh.env.fds[0] = null;
        try sh.push(.{ .exec = .{ .cmd = cmd } });
    }

    /// Binds a coprocess's descriptors in `NAME`, its pid in `NAME_PID` and `$!`.
    pub fn bindCoproc(sh: *Shell, name: Bytes, reader: Open, writer: Open, pid: u32) Error!void {
        assert(name.len > 0);
        assert(pid > jobs.main_pid);
        var fd: u32 = 63;
        while (fd > 10 and sh.env.fds[fd] != null) fd -= 1;
        sh.env.fds[fd] = reader;
        var wfd: u32 = fd;
        while (wfd > 10 and sh.env.fds[wfd] != null) wfd -= 1;
        sh.env.fds[wfd] = writer;
        const a = sh.alloc();
        if (sh.env.vars.get(name)) |v| if (!v.attrs.readonly) sh.env.vars.remove(name);
        try sh.assignKey(name, "0", try a.print("{d}", .{fd}));
        try sh.assignKey(name, "1", try a.print("{d}", .{wfd}));
        try sh.setVar(try a.print("{s}_PID", .{name}), .{ .value = try a.print("{d}", .{pid}) });
        sh.last_bg = pid;
        sh.status = 0;
    }

    fn deliverCoproc(sh: *Shell, name: Bytes, data: []u8) void {
        assert(sh.frames.items.len <= max_frames);
        var fd: u32 = 63;
        while (fd > 10 and sh.env.fds[fd] != null) fd -= 1;
        const in = sh.gpa.create(In) catch return sh.gpa.free(data);
        in.* = .{ .data = data, .pipe = true };
        sh.persist.append(sh.gpa, .{ .in = in }) catch {
            sh.gpa.destroy(in);
            return sh.gpa.free(data);
        };
        sh.env.fds[fd] = .{ .in = in };
        var wfd: u32 = fd;
        while (wfd > 10 and sh.env.fds[wfd] != null) wfd -= 1;
        const sink = sh.gpa.create(Out) catch return;
        sink.* = .{ .kind = .capture };
        sh.persist.append(sh.gpa, .{ .out = sink }) catch return sh.gpa.destroy(sink);
        sh.env.fds[wfd] = .{ .out = sink };
        const a = sh.alloc();
        if (sh.env.vars.get(name)) |v| if (!v.attrs.readonly) sh.env.vars.remove(name);
        sh.assignKey(name, "0", a.print("{d}", .{fd}) catch return) catch return;
        sh.assignKey(name, "1", a.print("{d}", .{wfd}) catch return) catch return;
        const pid = a.print("{s}_PID", .{name}) catch return;
        sh.setVar(pid, .{ .value = "4244" }) catch return;
        sh.last_bg = 4244;
        sh.status = 0;
        assert(fd < max_fd);
    }

    fn freeOpen(sh: *Shell, open: Open) void {
        assert(sh.next_fd >= 10);
        assert(sh.timeout_count <= max_timeouts);
        switch (open) {
            .out => |o| sh.freeOut(o),
            .in => |i| sh.freeIn(i),
            .both => |b| {
                sh.freeOut(b.out);
                sh.freeIn(b.in);
            },
        }
    }

    fn freeOut(sh: *Shell, o: *Out) void {
        assert(sh.next_fd >= 10);
        assert(sh.timeout_count <= max_timeouts);
        if (o.shared) return;
        freeRaw(sh.gpa, &o.data);
        if (o.path.len > 0) sh.gpa.free(o.path);
        sh.gpa.destroy(o);
    }

    fn freeIn(sh: *Shell, i: *In) void {
        assert(sh.next_fd >= 10);
        assert(sh.timeout_count <= max_timeouts);
        if (i.shared) return;
        if (i.data.len > 0) unreserve(sh.gpa, @constCast(i.data));
        sh.gpa.destroy(i);
    }

    /// Starts a subshell: the current state is saved and the shell runs on a copy.
    /// Enters a subshell and returns the shell's state, which the caller owns until
    /// `restore` puts it back.
    pub fn enterSubshell(sh: *Shell) Error!*Env {
        assert(sh.frames.items.len <= max_frames);
        const saved = try sh.gpa.create(Env);
        errdefer sh.gpa.destroy(saved);
        const copy = try sh.subshellEnv();
        saved.* = sh.env;
        sh.env = copy;
        sh.subshell += 1;
        assert(sh.subshell > 0);
        return saved;
    }

    /// A copy of the state for a subshell: traps reset as a fork resets them, and a new pid.
    fn subshellEnv(sh: *Shell) Error!Env {
        assert(sh.frames.items.len <= max_frames);
        var copy = try sh.env.clone(sh.gpa);
        for (&copy.traps, 0..) |*t, k| {
            const text = t.* orelse continue;
            const kept = text.len == 0 or (k == trap_err and copy.options.errtrace) or
                ((k == trap_debug or k == trap_return) and copy.options.functrace);
            if (kept) continue;
            if (copy.inherited[k]) |old| sh.gpa.free(old);
            copy.inherited[k] = text;
            t.* = null;
        }
        if (sh.kernel) |k| copy.pid = k.newPid();
        copy.ppid = sh.env.pid;
        copy.exec = false;
        copy.chld = 0;
        assert(copy.top == sh.env.top);
        return copy;
    }

    /// A process for an asynchronous list: a copy of the state with its own frames and
    /// scratch, which shares the volume and the descriptors' targets. Standard input reads
    /// `stdin`, empty, as bash reads `/dev/null` for an asynchronous list.
    pub fn fork(sh: *Shell, scratch: []u8, stdin: *In) Error!*Shell {
        assert(scratch.len > 0);
        const child = try sh.gpa.create(Shell);
        errdefer sh.gpa.destroy(child);
        child.* = .{
            .gpa = sh.gpa,
            .temp = .init(scratch),
            .ast = .init(sh.gpa),
            .env = try sh.subshellEnv(),
            .tree = sh.tree,
            .access = sh.access,
            .tmp = sh.tmp,
            .hidden = sh.hidden,
            .host = sh.host,
            .stdout = sh.stdout,
            .stderr = sh.stderr,
            .stdin = stdin,
            .fuel = sh.fuel,
            .memory = sh.memory / 2,
            .now = sh.now,
            .line = sh.line,
            .subshell = sh.subshell + 1,
            .random = sh.random +% child_seed,
            .next_fd = sh.next_fd,
            .kernel = sh.kernel,
        };
        child.env.owner = child.env.pid;
        child.env.fds[0] = .{ .in = stdin };
        errdefer child.release();
        try child.ownTargets();
        assert(child.env.pid != sh.env.pid);
        return child;
    }

    /// Copies the descriptor targets a frame of the parent owns, files and inputs, so the
    /// job's descriptors outlive the parent's command. Pipes and substitutions stay shared,
    /// and the parent waits for the job before it frees one.
    fn ownTargets(sh: *Shell) Error!void {
        assert(sh.frames.items.len == 0);
        for (&sh.env.fds, 0..) |*slot, fd| {
            const open = slot.* orelse continue;
            if (fd == 0) continue;
            const copy: Open = switch (open) {
                .in => |i| .{ .in = try sh.copyIn(i) },
                .out => |o| if (o.kind == .capture) continue else .{ .out = try sh.copyOut(o) },
                .both => |b| .{ .both = .{
                    .in = try sh.copyIn(b.in),
                    .out = if (b.out.kind == .capture) b.out else try sh.copyOut(b.out),
                } },
            };
            slot.* = copy;
        }
        assert(sh.env.fds[0] != null);
    }

    fn copyIn(sh: *Shell, i: *In) Error!*In {
        assert(i.pos <= i.data.len);
        if (i.shared) return i;
        const in = try sh.gpa.create(In);
        errdefer sh.gpa.destroy(in);
        in.* = .{ .data = try sh.gpa.dupe(u8, i.data[i.pos..]) };
        errdefer sh.gpa.free(in.data);
        try sh.persist.append(sh.gpa, .{ .in = in });
        assert(in.pos == 0);
        return in;
    }

    fn copyOut(sh: *Shell, o: *Out) Error!*Out {
        assert(o.kind != .capture);
        const out = try sh.gpa.create(Out);
        errdefer sh.gpa.destroy(out);
        const path = if (o.path.len > 0) try sh.gpa.dupe(u8, o.path) else "";
        out.* = .{ .kind = o.kind, .path = path };
        errdefer if (out.path.len > 0) sh.gpa.free(out.path);
        try sh.persist.append(sh.gpa, .{ .out = out });
        assert(out.kind == o.kind);
        return out;
    }

    /// Runs `text` as a job's commands, from the line the job starts on.
    pub fn startJob(sh: *Shell, text: Bytes, line: u32) Error!void {
        assert(sh.frames.items.len == 0);
        try sh.pushProgram(text, .main);
        sh.topFrame().kind.program.parser.lex.line = @max(line, 1);
        sh.topFrame().kind.program.parser.lex.step = 0;
        assert(sh.frames.items.len == 1);
    }

    /// Runs `cmd` as a pipeline stage in a process that `fork` made, as `stepPipeline` runs
    /// one in the shell: in a subshell of its state, counted at `level` plus one unless the
    /// stage is itself a `( )` subshell. The pipeline keeps `cmd` until the stage ends.
    pub fn startStage(sh: *Shell, parent: *const Shell, cmd: *const Command) Error!void {
        assert(sh.frames.items.len == 0);
        assert(parent.kernel != null);
        // The stage sees what a subshell of `parent` sees: its call stack, `$?`, PIPESTATUS,
        // loop depth, trap state and random sequence.
        for (parent.frames.items) |f| switch (f.kind) {
            .call, .program => try sh.frames.append(sh.gpa, f),
            else => {},
        };
        sh.base = @intCast(sh.frames.items.len);
        errdefer sh.abort();
        try sh.pipestatus.appendSlice(sh.gpa, parent.pipestatus.items);
        sh.status = parent.status;
        sh.cond = parent.cond;
        sh.loops = parent.loops;
        sh.last_bg = parent.last_bg;
        sh.random = parent.random;
        sh.srandom = parent.srandom;
        sh.in_debug = parent.in_debug;
        sh.in_err = parent.in_err;
        sh.in_return = parent.in_return;
        sh.trap_depth = parent.trap_depth;
        sh.debug_status = parent.debug_status;
        sh.err_line = parent.err_line;
        const saved = try sh.gpa.create(Env);
        errdefer sh.gpa.destroy(saved);
        saved.* = try sh.env.clone(sh.gpa);
        errdefer saved.deinit(sh.gpa);
        const uncounted = cmd.kind == .subshell and cmd.redirects.len == 0;
        sh.subshell = parent.subshell + 1 - @intFromBool(uncounted);
        try sh.push(.{ .subshell = .{ .saved = saved, .uncounted = uncounted } });
        try sh.push(.{ .exec = .{ .cmd = cmd } });
        assert(sh.frames.items.len == sh.base + 2);
    }

    /// Frees a process that `fork` made. Its shared descriptor targets stay.
    pub fn release(sh: *Shell) void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.kernel != null);
        sh.abort();
        sh.frames.deinit(sh.gpa);
        for (sh.persist.items) |o| sh.freeOpen(o);
        sh.persist.deinit(sh.gpa);
        sh.pipestatus.deinit(sh.gpa);
        if (sh.bind) |b| {
            b.deinit(sh.gpa);
            sh.gpa.destroy(b);
        }
        sh.history.deinit(sh.gpa);
        sh.completion.deinit(sh.gpa);
        sh.env.deinit(sh.gpa);
        sh.ast.deinit();
        sh.arith_cache.deinit();
        const gpa = sh.gpa;
        gpa.destroy(sh);
    }

    /// Ends every construct in progress.
    pub fn abort(sh: *Shell) void {
        assert(sh.frames.items.len <= max_frames);
        while (sh.frames.items.len > sh.base) sh.pop();
        // The copied frames belong to the shell that started the stage.
        sh.frames.items.len = 0;
        sh.base = 0;
        assert(sh.frames.items.len == 0);
    }

    /// Whether the process writes to `out` through a descriptor, now or once a subshell ends.
    pub fn writesTo(sh: *const Shell, out: *const Out) bool {
        assert(sh.frames.items.len <= max_frames);
        if (fdsWrite(&sh.env.fds, out)) return true;
        for (sh.frames.items) |*f| {
            const saved = switch (f.kind) {
                .subshell => |*x| x.saved,
                .capture => |*x| x.saved,
                else => continue,
            };
            if (fdsWrite(&saved.fds, out)) return true;
        }
        return false;
    }

    /// Whether a subshell of the process runs while `pid` waits for it to return.
    pub fn holdsPid(sh: *const Shell, pid: u32) bool {
        assert(sh.frames.items.len <= max_frames);
        assert(pid > 0);
        for (sh.frames.items) |*f| {
            const saved = switch (f.kind) {
                .subshell => |*x| x.saved,
                .capture => |*x| x.saved,
                else => continue,
            };
            if (saved.pid == pid) return true;
        }
        return false;
    }

    /// Counts a child process that ended, for the CHLD trap, as bash's waitchld does.
    pub fn childEnded(sh: *Shell) void {
        assert(sh.frames.items.len <= max_frames);
        if (sh.env.traps[17] == null) return;
        if (sh.env.chld < max_chld) sh.env.chld += 1;
        assert(sh.env.chld <= max_chld);
    }

    /// Runs the CHLD trap once for a child that ended, between two commands and outside any
    /// trap, as bash runs pending traps. Returns whether it pushed the trap.
    fn chldTrap(sh: *Shell) Error!bool {
        assert(sh.frames.items.len > 0);
        if (sh.env.chld == 0 or sh.trap_depth > 0) return false;
        const top = sh.topFrame().kind;
        if (top != .list and top != .program) return false;
        sh.env.chld -= 1;
        const text = sh.env.traps[17] orelse {
            sh.env.chld = 0;
            return false;
        };
        if (text.len == 0) return false;
        try sh.pushSignalTrap(text);
        return true;
    }

    /// Sends the shell a signal, which its trap or default action handles next.
    pub fn setSignal(sh: *Shell, sig: u32) void {
        assert(sig < trap_count);
        assert(sh.frames.items.len <= max_frames);
        if (sig != 0) sh.signal = sig;
    }

    fn restore(sh: *Shell, saved: *Env) void {
        assert(sh.frames.items.len <= max_frames);
        sh.signal_end = 0;
        sh.env.deinit(sh.gpa);
        sh.env = saved.*;
        sh.gpa.destroy(saved);
        assert(sh.subshell > 0);
        sh.subshell -= 1;
    }

    /// Runs frames until the stack is empty, the process blocks, or fuel runs out.
    pub fn run(sh: *Shell) Error!void {
        assert(sh.frames.items.len <= max_frames);
        while (sh.frames.items.len > sh.base) {
            if (sh.host) |host| if (host.stopped) |stop| if (stop.*) return;
            if (sh.proc) |p| if (p.state != .run) return;
            if (sh.fuel.* == 0) return error.Limit;
            assert(sh.fuel.* != 0);
            // A slice ends between steps, so the next one continues where it stopped.
            if (sh.kernel) |k| if (k.steps) |*left| {
                if (left.* == 0) return;
                left.* -= 1;
            };
            sh.fuel.* -= 1;
            if (sh.unwind != null) {
                @call(outline, unwindStep, .{sh});
                continue;
            }
            if (!jobs.quiet(sh)) jobs.takePending(sh, true);
            if (sh.signal != 0) {
                // The signal's unwind or trap runs before the frame on top takes a step.
                try @call(outline, deliverSignal, .{sh});
                continue;
            }
            if (try sh.chldTrap()) continue;
            try sh.step();
            jobs.preempt(sh);
        }
    }

    fn step(sh: *Shell) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const index = sh.frames.items.len - 1;
        const at: u32 = @intCast(index);
        switch (sh.frames.items[index].kind) {
            .program => try @call(outline, stepProgram, .{ sh, at }),
            .list => try @call(outline, stepList, .{ sh, at }),
            .pipeline => try @call(outline, stepPipeline, .{ sh, at }),
            .exec => @call(outline, stepExec, .{ sh, at }) catch |e|
                try @call(outline, failed, .{ sh, e }),
            .call => |*c| {
                if (!c.hidden and !c.returned) {
                    c.returned = true;
                    if (try sh.runReturn()) return;
                }
                sh.pop();
            },
            .capture => |c| {
                if (jobs.hold(sh, c.out)) return;
                if (c.funsub) return sh.pop();
                if (!try sh.subshellExit()) sh.pop();
            },
            .subshell => if (!try sh.subshellExit()) sh.pop(),
        }
    }

    /// Runs the EXIT trap a subshell set before the subshell ends. Returns whether it started.
    fn subshellExit(sh: *Shell) Error!bool {
        assert(sh.frames.items.len > 0);
        const trap = sh.env.traps[0] orelse return false;
        sh.env.traps[0] = null;
        defer sh.gpa.free(trap);
        try sh.pushTrap(trap);
        assert(sh.topFrame().kind == .program);
        sh.topFrame().kind.program.on_exit = true;
        return true;
    }

    /// Handles an expansion or redirection failure of the command on top.
    fn failed(sh: *Shell, err: Error) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Limit => return error.Limit,
            error.Fatal => {
                // Bash ends a `-c` command with 127 here, and a subshell, a script, or a
                // shell under `set -e` with 1.
                const c = sh.env.mode_c and sh.topLevel() and !sh.env.options.errexit;
                sh.status = if (c) 127 else 1;
                const stays = sh.env.options.interactive and sh.topLevel();
                sh.unwind = .{ .kind = if (stays) .discard else .exit };
            },
            // An expansion error drops the rest of the command line, as bash's
            // `jump_to_top_level (DISCARD)` does, and `set -e` ends the shell after one.
            error.Discard, error.Expansion => {
                sh.status = 1;
                const exits = err == error.Expansion and sh.env.options.errexit and
                    !sh.env.options.interactive;
                sh.unwind = .{ .kind = if (exits) .exit else .discard };
            },
            else => {
                if (err == error.Redirect) sh.redirect_failed = true;
                const special = err == error.Redirect and try sh.namesSpecial();
                if (unreported(err)) sh.reportFailure(err);
                sh.status = 1;
                sh.pop();
                // POSIX ends a non-interactive shell when a special builtin's redirection fails.
                if (special) sh.unwind = .{ .kind = .exit };
            },
        }
    }

    /// Reports a volume call that failed inside a command which did not report it, as a
    /// utility reports a failed call with its `strerror` text.
    fn reportFailure(sh: *Shell, err: Error) void {
        assert(sh.frames.items.len > 0);
        assert(unreported(err));
        const f = sh.topFrame();
        const argv: []const Bytes = if (f.kind == .exec) f.kind.exec.argv orelse &.{} else &.{};
        if (argv.len == 0) return sh.report("{s}", .{ioMessage(err)});
        sh.report("{s}: {s}", .{ argv[0], ioMessage(err) });
    }

    /// Defines a function, unless bash refuses its name or a readonly function holds it.
    fn defineFunction(sh: *Shell, f: @FieldType(syntax.Kind, "function")) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(f.name.len > 0);
        // bash's valid_function_word refuses a name with an expansion or a quote.
        if (std.mem.findAny(u8, f.name, "$'\"\\`") != null) {
            sh.report("`{s}': not a valid identifier", .{f.name});
            const exits = sh.env.options.posix and !sh.env.options.interactive;
            sh.status = if (exits) 2 else 1;
            if (exits) sh.unwind = .{ .kind = .exit };
            return sh.pop();
        }
        // POSIX interpretation 383: a function may not shadow a special builtin.
        if (sh.env.options.posix and builtins.isSpecial(f.name)) {
            sh.report("`{s}': is a special builtin", .{f.name});
            sh.status = 2;
            sh.unwind = .{ .kind = if (sh.env.options.interactive) .discard else .exit };
            return sh.pop();
        }
        const old = sh.env.functions.get(f.name);
        if (old != null and old.?.readonly) {
            sh.report("{s}: readonly function", .{f.name});
            sh.status = 1;
            return sh.pop();
        }
        try sh.define(f.name, try sh.withDocs(f.body, f.source));
        sh.status = 0;
        return sh.pop();
    }

    /// Whether bash forks to run `argv`: a program, not a function or a builtin.
    /// The program the current command forks to run, or null when the shell runs it itself
    /// or the process runs only that command, which takes its place.
    pub fn forkedProgram(sh: *Shell) ?Bytes {
        assert(sh.frames.items.len > 0);
        assert(sh.timeout_count <= max_timeouts);
        if (sh.env.exec) return null;
        const f = sh.topFrame();
        if (f.kind != .exec) return null;
        const argv = f.kind.exec.argv orelse return null;
        return if (sh.runsProgram(argv)) argv[0] else null;
    }

    fn runsProgram(sh: *Shell, argv: []const Bytes) bool {
        assert(sh.frames.items.len > 0);
        assert(argv.len <= max_len);
        if (argv.len == 0) return false;
        return !builtins.isBuiltin(argv[0]) and !sh.env.functions.contains(argv[0]);
    }

    /// Whether the command of the top frame names a special builtin in a non-interactive
    /// POSIX shell.
    fn namesSpecial(sh: *Shell) Error!bool {
        assert(sh.frames.items.len > 0);
        assert(sh.timeout_count <= max_timeouts);
        if (!sh.env.options.posix or sh.env.options.interactive) return false;
        const f = sh.topFrame();
        if (f.kind != .exec) return false;
        const x = &f.kind.exec;
        if (x.cmd.kind != .simple or x.cmd.kind.simple.len == 0) return false;
        const words = x.cmd.kind.simple[0..1];
        const fields = expand.fields(sh, sh.alloc(), x.subs.items, words) catch return false;
        if (fields.len == 0 or fields[0].len == 0) return false;
        return builtins.isSpecial(fields[0]);
    }
    fn unwindStep(sh: *Shell) void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const u = sh.unwind.?;
        const f = sh.topFrame();
        switch (f.kind) {
            .exec => |*x| if (isLoop(x.cmd) and (u.kind == .brk or u.kind == .cont)) {
                if (u.count > 1) {
                    sh.unwind.?.count -= 1;
                    return sh.pop();
                }
                sh.unwind = null;
                // The loop ends with the status `break` left, which a trap restores.
                if (u.kind == .brk) sh.pop();
                return;
            },
            .call => |*c| if (u.kind != .exit and u.kind != .discard) {
                sh.unwind = null;
                if (!c.hidden and !c.returned) {
                    c.returned = true;
                    if (sh.runReturn() catch false) return;
                }
                return sh.pop();
            },
            .program => |*p| {
                if (u.kind == .ret and p.kind == .source) {
                    sh.unwind = null;
                    if (!p.returned) {
                        p.returned = true;
                        if (sh.runReturn() catch false) return;
                    }
                    return sh.pop();
                }
                if (u.kind == .discard and p.kind == .main) {
                    sh.unwind = null;
                    return;
                }
                // An error that drops the rest of a line of `eval` or `source` text goes on
                // with its next line, as bash's parse_and_execute catches DISCARD.
                if (u.kind == .discard and (p.kind == .source or p.discards)) {
                    sh.unwind = null;
                    sh.status = 1;
                    return;
                }
                if (u.kind == .exit and p.kind == .main and sh.env.traps[0] != null and !p.ending) {
                    sh.unwind = null;
                    p.ending = true;
                    return;
                }
            },
            .capture, .subshell => {
                if (u.kind == .discard) sh.status = 1;
                sh.unwind = null;
                const started = sh.subshellExit() catch false;
                if (!started) sh.pop();
                return;
            },
            else => {},
        }
        sh.pop();
    }

    /// Starts a program frame that parses `src` one complete command at a time.
    pub fn pushProgram(sh: *Shell, src: Bytes, kind: @FieldType(Program, "kind")) Error!void {
        assert(sh.frames.items.len <= max_frames);
        const arena = try sh.gpa.create(Bump);
        arena.* = .init(sh.gpa);
        const scratch = sh.gpa.create(Bump) catch |e| {
            sh.gpa.destroy(arena);
            return e;
        };
        scratch.* = .init(sh.gpa);
        const parser = sh.gpa.create(syntax.Parser) catch |e| {
            sh.gpa.destroy(scratch);
            sh.gpa.destroy(arena);
            return e;
        };
        parser.* = syntax.Parser.init(arena.allocator(), src);
        parser.scratch = scratch;
        parser.gpa = sh.gpa;
        if (kind != .main and kind != .source) parser.lex.line = @max(sh.line, 1);
        sh.push(.{ .program = .{
            .arena = arena,
            .scratch = scratch,
            .parser = parser,
            .kind = kind,
            .src = src,
        } }) catch |e| {
            sh.gpa.destroy(parser);
            arena.deinit();
            sh.gpa.destroy(arena);
            scratch.deinit();
            sh.gpa.destroy(scratch);
            return e;
        };
        assert(sh.frames.items.len > 0);
    }

    /// Starts PROMPT_COMMAND, each element of an array in turn, each with the status before
    /// the first, as bash 5.3's execute_prompt_command runs them. Returns whether one started.
    fn promptCommand(sh: *Shell) Error!bool {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        // Bash ignores an associative PROMPT_COMMAND.
        const named = sh.env.vars.get("PROMPT_COMMAND");
        if (named != null and named.?.value == .assoc) return false;
        const v = try sh.lookupVar(sh.alloc(), "PROMPT_COMMAND", "@");
        const last = try sh.alloc().dupe(u8, sh.scalar("_") orelse "");
        var started = false;
        var k = v.list.len;
        while (k > 0) {
            k -= 1;
            if (v.list[k].len == 0) continue;
            try sh.pushTrap(v.list[k]);
            sh.topFrame().kind.program.underscore = last;
            started = true;
        }
        return started;
    }

    /// Runs the EXIT trap of a main program that ended, then ends the program.
    fn endProgram(sh: *Shell) Error!void {
        assert(sh.frames.items.len > 0);
        assert(sh.topFrame().kind == .program);
        if (sh.env.traps[0]) |trap| {
            sh.env.traps[0] = null;
            defer sh.gpa.free(trap);
            try sh.pushTrap(trap);
            sh.topFrame().kind.program.on_exit = true;
            return;
        }
        return sh.pop();
    }

    fn stepProgram(sh: *Shell, index: u32) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const p = &sh.frames.items[index].kind.program;
        if (p.ending) return sh.endProgram();
        // A sourced file that ran its RETURN trap ends, also after `return`.
        if (p.returned) return sh.pop();
        // `set -t` ends the shell after it reads and runs one command (bash's onecmd).
        if (p.started and p.kind == .main and sh.env.options.onecmd) return sh.endProgram();
        if (p.started and p.parser.lex.src.ptr == p.src.ptr) {
            p.parser.dropGiven();
            p.arena.reset();
            p.parser.blocks = .empty;
            p.parser.lex.pending = .empty;
            p.parser.active = .empty;
        }
        if (!p.started and p.load_history) try history.load(sh);
        p.started = true;
        p.parser.extglob = sh.env.options.extglob;
        p.parser.aliases = if (sh.env.options.expand_aliases) &sh.env.aliases else null;
        // A `-c` string runs through parse_and_execute, which records and expands no history.
        const recorded = sh.env.options.history and !sh.env.mode_c;
        const reads = p.kind == .main and (p.prompts or recorded);
        if (p.kind == .main and p.prompts and !p.prompted) {
            p.prompted = true;
            if (try sh.promptCommand()) return;
        }
        if (reads and sh.env.options.histexpand) try sh.expandHistory(index);
        const from = feedIn(p);
        // A shell that reads its commands from standard input reads no more once it closes.
        const closed = p.feed != null and sh.env.fds[0] == null;
        const cmds = if (closed) null else nextFed(p) catch |e| switch (e) {
            error.Syntax => return sh.syntaxError(index),
            else => |x| return x,
        };
        if (reads) try sh.readLines(index, from, cmds == null);
        p.prompted = false;
        const list = cmds orelse {
            if (p.kind == .main and sh.env.traps[0] != null) {
                p.ending = true;
                return;
            }
            // bash's source_file runs the RETURN trap after the file's last command.
            if (p.kind == .source and !p.returned) {
                p.returned = true;
                if (try sh.runReturn()) return;
            }
            return sh.pop();
        };
        // A blank or comment-only line runs no command, so the command number stays.
        if (p.kind == .main and !sh.env.mode_c and list.len > 0) sh.env.commands +|= 1;
        if (sh.env.options.noexec) return;
        const src = p.parser.lex.src;
        const rest = std.mem.trim(u8, src[@min(p.parser.lex.i, src.len)..], " \t\n");
        // Only `$(< FILE)` reads the file: `<(< FILE)` runs an empty command.
        const below = if (index > 0) sh.frames.items[index - 1].kind else null;
        const psub = if (below) |k| k == .capture and k.capture.psub else false;
        if (p.kind == .sub and from == 0 and rest.len == 0 and !psub and readsFile(list)) {
            return sh.push(.{ .list = .{ .cmds = try fileCat(p.arena.allocator(), list[0]) } });
        }
        try sh.push(.{ .list = .{ .cmds = list } });
    }

    /// Moves the parser past what the program's commands read from its standard input.
    /// Returns where the parser starts.
    fn feedIn(p: *Program) u32 {
        assert(p.parser.lex.i <= p.parser.lex.src.len);
        const in = p.feed orelse return p.parser.lex.i;
        assert(p.feed_base <= in.data.len);
        if (p.parser.lex.src.ptr != p.src.ptr) return p.parser.lex.i;
        const at: u32 = @intCast(@min(in.pos, in.data.len));
        if (at <= p.feed_base + p.parser.lex.i) return p.parser.lex.i;
        const to = @min(at - p.feed_base, @as(u32, @intCast(p.src.len)));
        const skipped = p.src[p.parser.lex.i..to];
        p.parser.lex.line += @intCast(std.mem.countScalar(u8, skipped, '\n'));
        p.parser.lex.i = to;
        return to;
    }

    /// Parses the next commands and leaves standard input where the parser stopped, for
    /// the commands to read on.
    fn nextFed(p: *Program) syntax.Error!?[]const Command {
        assert(p.parser.lex.i <= p.parser.lex.src.len);
        const cmds = try p.parser.next();
        const in = p.feed orelse return cmds;
        assert(p.feed_base <= in.data.len);
        if (p.parser.lex.src.ptr != p.src.ptr) return cmds;
        in.pos = @max(in.pos, p.feed_base + p.parser.lex.i);
        return cmds;
    }

    /// Whether a command substitution is `$(< FILE)` alone, which bash's command_substitute
    /// answers by reading the file itself.
    fn readsFile(list: []const Command) bool {
        assert(list.len <= max_len);
        if (list.len != 1) return false;
        const c = list[0];
        if (c.kind != .simple or c.kind.simple.len != 0 or c.redirects.len != 1) return false;
        return c.redirects[0].op == .read and c.redirects[0].fd == null;
    }

    /// The command that copies a `$(< FILE)` file to the output: the shell's own `cat`.
    fn fileCat(a: Allocator, c: Command) Error![]const Command {
        assert(c.kind == .simple);
        assert(c.redirects.len == 1);
        const words = try a.dupe(Word, &.{
            .{ .raw = "command", .line = c.line },
            .{ .raw = "cat", .line = c.line },
        });
        var copy = c;
        copy.kind = .{ .simple = words };
        return a.dupe(Command, &.{copy});
    }

    /// Echoes the lines a command took after prompts, and records them in the history.
    fn readLines(sh: *Shell, index: u32, from: u32, end: bool) Error!void {
        assert(sh.frames.items.len <= max_frames);
        const p = &sh.frames.items[index].kind.program;
        const src = p.parser.lex.src;
        assert(from <= src.len);
        const stop = @min(p.parser.lex.i, src.len);
        var text = if (from <= stop) src[from..stop] else "";
        if (text.len > 0 and text[text.len - 1] == '\n') text = text[0 .. text.len - 1];
        const a = sh.alloc();
        if (p.prompts) {
            var it = std.mem.splitScalar(u8, text, '\n');
            var first = true;
            const blank_end = end and text.len == 0;
            while (it.next()) |line| {
                if (blank_end) break;
                const blank = std.mem.trim(u8, line, " \t").len == 0;
                const name: Bytes = if (first or blank) "PS1" else "PS2";
                const ps = sh.scalar(name) orelse "";
                try sh.write(2, try a.print("{s}{s}\n", .{ try sh.promptText(ps), line }));
                if (!blank) first = false;
            }
            if (end) {
                const ps1 = try sh.promptText(sh.scalar("PS1") orelse "");
                try sh.write(2, try a.print("{s}exit\n", .{ps1}));
            }
        }
        if (!sh.env.options.history or end) return;
        const entry = std.mem.trim(u8, text, "\n");
        assert(entry.len <= text.len);
        if (std.mem.trim(u8, entry, " \t").len == 0) return;
        try history.record(sh, try joinLines(a, entry));
    }

    /// Joins a command's lines as `cmdhist` saves them: with `; `, or a space after a line
    /// that ends in a keyword or an operator.
    fn joinLines(a: Allocator, text: Bytes) Error!Bytes {
        assert(text.len <= max_len);
        if (std.mem.findScalar(u8, text, '\n') == null) return text;
        var out: std.ArrayList(u8) = .empty;
        var it = std.mem.splitScalar(u8, text, '\n');
        var prev: Bytes = "";
        while (it.next()) |line| {
            if (out.items.len > 0) {
                const t = std.mem.trimEnd(u8, prev, " \t");
                assert(t.len <= prev.len);
                const words = [_]Bytes{ "do", "then", "else", "{", "|", "&&", "||", "in", "(" };
                const joins = for (words) |k| {
                    if (std.mem.endsWith(u8, t, k)) break true;
                } else false;
                try out.appendSlice(a, if (joins) " " else "; ");
            }
            try out.appendSlice(a, line);
            prev = line;
        }
        assert(out.items.len >= text.len / 2);
        return out.items;
    }

    /// Applies history expansion to the next line of a program, as bash does to each line
    /// it reads.
    fn expandHistory(sh: *Shell, index: u32) Error!void {
        assert(sh.frames.items.len <= max_frames);
        const p = &sh.frames.items[index].kind.program;
        const src = p.parser.lex.src;
        const at = p.parser.lex.i;
        if (at >= src.len) return;
        assert(at < src.len);
        const eol = std.mem.findScalarPos(u8, src, at, '\n') orelse src.len;
        const line = src[at..eol];
        const expanded = history.expandLine(sh, line) catch {
            p.parser.lex.i = @intCast(@min(eol + 1, src.len));
            sh.status = 1;
            return;
        } orelse return;
        try sh.write(2, try sh.alloc().print("{s}\n", .{expanded}));
        const a = p.arena.allocator();
        const joined = try std.mem.concat(a, u8, &.{ src[0..at], expanded, src[eol..] });
        assert(joined.len <= std.math.maxInt(u32));
        p.parser.lex.src = joined;
    }

    /// Expands a prompt string: its escapes, as bash's `decode_prompt_string` does, then
    /// with `promptvars` its parameters and command substitutions.
    pub fn promptText(sh: *Shell, raw: Bytes) Error!Bytes {
        assert(sh.frames.items.len <= max_frames);
        const a = sh.alloc();
        const vars_on = builtins.shoptGet(sh, "promptvars");
        const decoded = try prompt.decode(sh, a, raw, .{
            .promptvars = vars_on,
            .editing = sh.env.options.interactive,
        });
        if (!vars_on) return decoded;
        return sh.runtimeString(a, decoded, .heredoc) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Limit => error.Limit,
            else => decoded,
        };
    }

    /// Expands a string read at run time, running its command substitutions in a nested
    /// shell, since no parse precomputed them.
    pub fn runtimeString(
        sh: *Shell,
        a: Allocator,
        raw: Bytes,
        mode: expand.Mode,
    ) expand.Error!Bytes {
        assert(sh.frames.items.len <= max_frames);
        assert(raw.len <= max_len);
        const subs = try sh.runtimeSubs(a, raw, mode == .heredoc);
        return expand.string(sh, a, subs, raw, .{ .mode = mode });
    }

    /// Runs the command substitutions of a string read at run time in a nested shell, keyed
    /// by their place in `raw` as a parse keys them.
    pub fn runtimeSubs(sh: *Shell, a: Allocator, raw: Bytes, heredoc: bool) Error![]const Sub {
        assert(sh.frames.items.len <= max_frames);
        assert(raw.len <= max_len);
        var list: std.ArrayList(Bytes) = .empty;
        try scanSubs(a, raw, &list, heredoc);
        var subs: std.ArrayList(Sub) = .empty;
        for (list.items) |sub| {
            const body = if (sub[0] == '`')
                try backtick(a, sub[1 .. sub.len - 1], false)
            else
                sub[2 .. sub.len - 1];
            const r = try sh.runSync(a, body, "");
            try subs.append(a, .{ .at = @intFromPtr(sub.ptr), .text = r.stdout, .src = sub });
            assert(subs.items.len > 0);
        }
        assert(subs.items.len == list.items.len);
        return subs.items;
    }

    /// Runs a command line to its end in a nested shell on the same volume, with the
    /// exported variables. Both streams live in `a`.
    pub fn runSync(sh: *Shell, a: Allocator, cmd: Bytes, stdin: Bytes) Error!Result {
        assert(sh.frames.items.len <= max_frames);
        var access = sh.access;
        access.cwd = sh.env.phys orelse sh.env.cwd;
        var host = sh.host;
        if (host) |*h| h.waiting = null;
        const r = try process(sh.gpa, .{
            .argv = &.{ "-c", cmd },
            .name = "sh",
            .stdin = stdin,
            .env = try sh.exported(a),
            .tree = sh.tree,
            .access = access,
            .tmp = sh.tmp,
            .hidden = sh.hidden,
            .fuel = sh.fuel.*,
            .memory = sh.memory / 2,
            .host = host,
        });
        // The nested shell spent the caller's fuel, so the caller keeps only what it left.
        assert(r.fuel_left <= sh.fuel.*);
        sh.fuel.* = r.fuel_left;
        defer sh.gpa.free(r.stdout);
        defer sh.gpa.free(r.stderr);
        const out: Result = .{
            .stdout = try a.dupe(u8, r.stdout),
            .stderr = try a.dupe(u8, r.stderr),
            .status = r.status,
        };
        assert(out.stdout.len == r.stdout.len);
        return out;
    }

    /// Runs a trap's text. The status before it returns when it ends.
    pub fn pushTrap(sh: *Shell, text: Bytes) Error!void {
        assert(sh.frames.items.len <= max_frames);
        const copy = try sh.alloc().dupe(u8, text);
        try sh.pushProgram(copy, .trap);
        sh.trap_depth += 1;
        const prog = &sh.topFrame().kind.program;
        // The program's arena resets after each command, so the copy lives on the heap.
        prog.pipestatus = try sh.gpa.dupe(u8, sh.pipestatus.items);
        sh.topFrame().kind.program.status = sh.status;
        assert(sh.topFrame().kind == .program);
    }

    /// Runs a signal's trap, whose lines count from 1, as bash's run_pending_traps parses
    /// the text as a new string.
    fn pushSignalTrap(sh: *Shell, text: Bytes) Error!void {
        assert(text.len > 0);
        try sh.pushTrap(text);
        const prog = &sh.topFrame().kind.program;
        prog.parser.lex.line = 1;
        assert(prog.kind == .trap);
    }

    fn syntaxError(sh: *Shell, index: u32) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const p = &sh.frames.items[index].kind.program;
        const f = p.parser.failure;
        sh.line = f.line;
        const lex = &p.parser.lex;
        if (lex.unclosed != 0) {
            sh.line = lex.unclosed_line;
            sh.reportSyntax(p.kind, "unexpected EOF while looking for matching `{c}'", .{
                lex.unclosed,
            });
        } else if (f.eof) {
            if (f.opener.len > 0) {
                sh.reportSyntax(
                    p.kind,
                    "syntax error: unexpected end of file from `{s}' command on line {d}",
                    .{ f.opener, f.opened },
                );
            } else sh.reportSyntax(p.kind, "syntax error: unexpected end of file", .{});
        } else {
            const looking = if (f.in_sub) " while looking for matching `)'" else "";
            sh.reportSyntax(
                p.kind,
                "syntax error near unexpected token `{s}'{s}",
                .{ f.token, looking },
            );
            const src = p.parser.lex.src;
            const first = if (p.kind == .main) @as(u32, 1) else @max(sh.line, 1);
            const text = lineOf(src, f.line -| first);
            sh.reportSyntax(p.kind, "`{s}'", .{std.mem.trimEnd(u8, text, "\n")});
        }
        sh.status = 2;
        const drops = sh.env.options.interactive and sh.topLevel() and !f.eof;
        if (p.kind == .main and (drops or f.goes_on)) {
            // An interactive shell drops the rest of the line and reads the next one, as
            // any shell does after an error in a compound assignment.
            const src = p.parser.lex.src;
            var offset: u32 = 0;
            for (0..f.line) |_| {
                const nl = std.mem.findScalarPos(u8, src, offset, '\n') orelse src.len;
                offset = @intCast(@min(nl + 1, src.len));
            }
            // Commands that ran may still be referenced, so their buffers stay until `pop`.
            const given = p.parser.given;
            p.parser.given = .empty;
            p.parser.release();
            p.parser.* = syntax.Parser.init(p.arena.allocator(), src);
            p.parser.scratch = p.scratch;
            p.parser.gpa = sh.gpa;
            p.parser.given = given;
            p.parser.lex.i = @intCast(offset);
            p.parser.lex.line = f.line + 1;
            return;
        }
        if (p.kind == .main) {
            sh.unwind = .{ .kind = .exit };
            return;
        }
        // A syntax error in a sourced file or an eval ends a non-interactive POSIX shell.
        const posix = sh.env.options.posix and !sh.env.options.interactive;
        const fatal = posix and (p.kind == .source or p.kind == .eval);
        sh.pop();
        if (fatal) sh.unwind = .{ .kind = .exit };
    }

    fn stepList(sh: *Shell, index: u32) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const l = &sh.frames.items[index].kind.list;
        if (l.exit_after) {
            l.exit_after = false;
            sh.unwind = .{ .kind = .exit };
            return;
        }
        if (l.err_again) |status| {
            // Bash runs the ERR trap after it waits for the subshell and again for the
            // pipeline (execute_cmd.c, execute_command_internal and execute_connection).
            l.err_again = null;
            sh.status = status;
            if (sh.unwind == null) if (sh.env.traps[trap_err]) |trap| return sh.pushErr(trap);
        }
        if (l.running) {
            l.running = false;
            if (try sh.endPipeline(l)) return;
            l.i = l.end;
        }
        if (l.i >= l.cmds.len) return sh.pop();
        assert(l.i < l.cmds.len);
        var j = l.i;
        while (j + 1 < l.cmds.len and (l.cmds[j].next == .pipe or l.cmds[j].next == .pipe_both)) {
            j += 1;
        }
        l.end = j + 1;
        if (l.i > 0) {
            const link = l.cmds[l.i - 1].next;
            const ok = sh.status == 0;
            const skip = (link == .and_if and !ok) or (link == .or_if and ok);
            if (skip) {
                l.i = l.end;
                return;
            }
        }
        if (sh.kernel != null and try sh.startAsync(l)) return;
        const first = &l.cmds[l.i];
        const link = l.cmds[l.end - 1].next;
        l.negate = first.negate;
        l.timed = first.time;
        l.time_posix = first.time_posix;
        l.exempt = link == .and_if or link == .or_if or first.negate;
        if (l.exempt) sh.cond += 1;
        l.running = true;
        l.err_set = sh.env.traps[trap_err] != null;
        if (first.coproc != null and l.end - l.i == 1) return sh.startCoproc(index, first);
        if (l.end - l.i > 1) return sh.push(.{ .pipeline = .{ .cmds = l.cmds[l.i..l.end] } });
        try sh.push(.{ .exec = .{ .cmd = first } });
    }

    /// Runs the ERR trap, which runs no ERR trap for its own failures (SIG_INPROGRESS).
    fn pushErr(sh: *Shell, trap: Bytes) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(!sh.in_err);
        try sh.pushTrap(trap);
        sh.topFrame().kind.program.err = true;
        sh.in_err = true;
    }

    /// Settles the status of the pipeline that ended and runs the ERR trap or `set -e` for
    /// it. Returns whether the list waits for the trap or ends.
    fn endPipeline(sh: *Shell, l: *List) Error!bool {
        assert(l.end > l.i);
        assert(l.end <= l.cmds.len);
        if (l.negate) sh.status = @intFromBool(sh.status == 0);
        if (l.timed) try sh.reportTime(l.time_posix);
        if (l.exempt) sh.cond -= 1;
        const last = l.cmds[l.end - 1];
        if (last.next == .background) {
            sh.last_bg = 4243;
            sh.status = 0;
            return false;
        }
        const redirect_failed = sh.redirect_failed;
        sh.redirect_failed = false;
        if (sh.status == 0 or l.exempt or sh.cond != 0) return false;
        // The ERR trap runs only after a command bash's execute_command_internal checks: a
        // pipeline, a simple command, `(( ))`, `[[ ]]` or a subshell, not a group or `if`,
        // unless the command's redirection failed.
        const checked = redirect_failed or l.end - l.i > 1 or switch (last.kind) {
            .simple, .arith, .cond, .subshell => true,
            else => false,
        };
        if (sh.env.traps[trap_err]) |trap| if (!sh.in_err and checked and l.err_set) {
            const ps = sh.pipestatus.items;
            const piped = l.end - l.i > 1 and ps.len > 1 and ps[ps.len - 1] != 0;
            if (last.kind == .subshell and piped) l.err_again = sh.status;
            l.i = l.end;
            l.exit_after = sh.env.options.errexit;
            // The trap reads the failed command's line, as a function call restores its own.
            // A compound command whose redirection failed set none, so the last one stays.
            if (last.kind == .simple) sh.line = last.line;
            if (last.kind != .simple and redirect_failed) sh.line = sh.err_line;
            try sh.pushErr(trap);
            return true;
        };
        // A group, loop, `if` or `case` that ends in a failure set -e ignored inside it does
        // not end the shell, and any other failure inside it ended the shell already.
        if (!sh.env.options.errexit or !checked) return false;
        sh.unwind = .{ .kind = .exit };
        return true;
    }

    /// Writes the report of a timed pipeline to standard error in TIMEFORMAT, as bash's
    /// print_formatted_time does. The shell's own processes take no measurable time, so
    /// each figure is zero.
    fn reportTime(sh: *Shell, posix: bool) Error!void {
        assert(sh.frames.items.len <= max_frames);
        const default = "\nreal\t%3lR\nuser\t%3lU\nsys\t%3lS";
        const posix_fmt = "real %2R\nuser %2U\nsys %2S";
        const fmt = if (posix) posix_fmt else sh.scalar("TIMEFORMAT") orelse default;
        if (fmt.len == 0) return;
        const a = sh.alloc();
        var out: std.ArrayList(u8) = .empty;
        var i: u32 = 0;
        while (i < fmt.len) : (i += 1) {
            if (fmt[i] != '%' or i + 1 >= fmt.len) {
                try out.append(a, fmt[i]);
                continue;
            }
            i += 1;
            if (fmt[i] == '%') {
                try out.append(a, '%');
                continue;
            }
            if (fmt[i] == 'P') {
                try out.appendSlice(a, "100.00");
                continue;
            }
            const digits: u8 = if (std.ascii.isDigit(fmt[i])) @min(fmt[i] - '0', 3) else 3;
            if (std.ascii.isDigit(fmt[i]) and i + 1 < fmt.len) i += 1;
            const long = fmt[i] == 'l' and i + 1 < fmt.len;
            if (long) i += 1;
            if (std.mem.findScalar(u8, "RUS", fmt[i]) == null) {
                sh.report("TIMEFORMAT: `{c}': invalid format character", .{fmt[i]});
                return;
            }
            if (long) try out.appendSlice(a, "0m");
            try out.append(a, '0');
            if (digits > 0) try out.append(a, '.');
            try out.appendNTimes(a, '0', digits);
            if (long) try out.append(a, 's');
        }
        try out.append(a, '\n');
        assert(out.items.len > 0);
        try sh.write(2, out.items);
    }

    /// Starts the and-or list at `l.i` as a job when `&` ends it. Returns whether it did.
    fn startAsync(sh: *Shell, l: *List) Error!bool {
        assert(l.i < l.cmds.len);
        if (l.i > 0 and l.cmds[l.i - 1].next != .seq and l.cmds[l.i - 1].next != .background) {
            return false;
        }
        var k = l.i;
        while (k + 1 < l.cmds.len) : (k += 1) switch (l.cmds[k].next) {
            .pipe, .pipe_both, .and_if, .or_if => {},
            else => break,
        };
        if (l.cmds[k].next != .background) return false;
        if (l.cmds[l.i].coproc != null) return false;
        _ = try jobs.spawn(sh, l.cmds[l.i .. k + 1]);
        sh.status = 0;
        l.i = k + 1;
        l.end = l.i;
        assert(l.i <= l.cmds.len);
        return true;
    }

    /// Ends the stage before the one that just ended with SIGPIPE when the pipe between them
    /// held more unread bytes than its 64 KiB buffer: the writer blocked on the full pipe,
    /// and the reader's exit broke it. A simple command dies of the signal, where a
    /// compound stage goes on and keeps its own status. ripgrep, and a writer that ignores
    /// the signal, stop at the broken pipe instead.
    fn brokenPipe(sh: *const Shell, p: *Pipeline, in: *const In) void {
        assert(p.statuses.items.len >= 2);
        assert(p.k >= 2);
        const unread = in.data.len -| in.pos;
        const writer = p.statuses.items.len - 2;
        if (p.statuses.items[writer] != 0) return;
        if (unread <= 64 << 10 and !sh.leftEarly(p, in)) return;
        const words = switch (p.cmds[p.k - 2].kind) {
            .simple => |w| w,
            else => return,
        };
        if (words.len > 0 and std.mem.eql(u8, words[0].raw, "rg")) return;
        const trap = sh.env.traps[13];
        if (sh.ignores(13) or (trap != null and trap.?.len == 0)) return;
        p.statuses.items[writer] = 141;
    }

    /// The most bytes one pipe of this process holds: an eighth of its memory, so the pipes
    /// on both sides of a stage, as they double, stay within the half its scratch leaves.
    fn pipeCap(sh: *const Shell) u32 {
        assert(sh.memory > 0);
        const cap = @max(sh.memory / 8, 4096);
        assert(cap <= sh.memory);
        return cap;
    }

    /// Fails the run at its memory bound when a pipe's writer stopped at the pipe's bound
    /// and its reader read every byte, so the reader saw an end the writer never wrote. A
    /// reader that left bytes, as `read` does, needed no more. One that SIGPIPE ended and
    /// whose output follows its input line by line, such as `cat` before `head`, wrote
    /// what it would have written anyway.
    fn overflow(p: *const Pipeline, in: *const In) Error!void {
        assert(p.k >= 2);
        assert(p.statuses.items.len >= 2);
        if (!in.overflowed or in.pos < in.data.len) return;
        const status = p.statuses.items[p.statuses.items.len - 1];
        if (status == 128 + 13 and streams(&p.cmds[p.k - 1])) return;
        return error.OutOfMemory;
    }

    /// Whether `cmd` is a utility whose output follows its input line by line, so a prefix of
    /// its input yields a prefix of its output.
    fn streams(cmd: *const Command) bool {
        const words = switch (cmd.kind) {
            .simple => |w| w,
            else => return false,
        };
        if (words.len == 0) return false;
        const streaming = [_]Bytes{ "cat", "tee", "tr", "cut", "grep", "sed" };
        for (streaming) |name| if (std.mem.eql(u8, words[0].raw, name)) return true;
        return false;
    }

    /// Whether the reader ended before its writer wrote: a reader that reads nothing and
    /// runs no program, after a program, which takes longer to start, or after a builtin
    /// whose output fills a 4 KiB stdio buffer. bash 5.3 shows 141 for 20 of 20 runs of
    /// `seq 1 100 | x=1` and `printf '%s\n' {0..1000} | true`, and 0 for `echo hi | true`.
    fn leftEarly(sh: *const Shell, p: *const Pipeline, in: *const In) bool {
        assert(p.k >= 2);
        assert(in.pos <= in.data.len);
        if (in.pos != 0 or in.data.len == 0) return false;
        const reader = switch (p.cmds[p.k - 1].kind) {
            .simple => |w| w,
            else => return false,
        };
        for (reader) |w| {
            const eq = std.mem.findScalar(u8, w.raw, '=') orelse w.raw.len;
            if (eq < w.raw.len and syntax.assignment(w.raw[0 .. eq + 1])) continue;
            if (!std.mem.eql(u8, w.raw, "true") and !std.mem.eql(u8, w.raw, ":")) return false;
            break;
        }
        const writer = switch (p.cmds[p.k - 2].kind) {
            .simple => |w| w,
            else => return false,
        };
        if (writer.len == 0) return false;
        const name = writer[0].raw;
        return in.data.len >= 4096 or (!builtins.isBuiltin(name) and
            !sh.env.functions.contains(name));
    }

    /// Notes where a pipe's reader stops when it is `head -n N`, `head -N` or `head -c N`
    /// with no file, so the pipe breaks under its writer as the writer runs.
    fn headReader(o: *Out, reader: *const Command) void {
        assert(o.pipe);
        assert(o.stop_count == null);
        const words = switch (reader.kind) {
            .simple => |w| w,
            else => return,
        };
        if (words.len < 2 or words.len > 3 or !std.mem.eql(u8, words[0].raw, "head")) return;
        const opt = words[1].raw;
        const bytes = std.mem.startsWith(u8, opt, "-c");
        const lines = std.mem.startsWith(u8, opt, "-n");
        if (opt.len < 2 or opt[0] != '-') return;
        if (words.len == 3 and opt.len != 2) return;
        if (words.len == 3 and !bytes and !lines) return;
        const skip: u32 = if (bytes or lines) 2 else 1;
        const value = if (words.len == 3) words[2].raw else opt[skip..];
        o.stop_count = std.fmt.parseInt(u64, value, 10) catch return;
        o.stop_bytes = bytes;
    }

    /// The status of the stage that just ended. A forked builtin that failed an assignment
    /// exits with EX_BADASSIGN, 260, which its parent reads as 4.
    fn stageStatus(sh: *Shell, p: *const Pipeline) u8 {
        assert(p.k > 0);
        assert(p.k <= p.cmds.len);
        const forked_simple = p.cmds[p.k - 1].kind == .simple and
            !(p.k == p.cmds.len and sh.env.options.lastpipe);
        const bad = sh.bad_assign and forked_simple and sh.status == 1;
        sh.bad_assign = false;
        return if (bad) 4 else sh.status;
    }

    fn stepPipeline(sh: *Shell, index: u32) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        var p = &sh.frames.items[index].kind.pipeline;
        // After the DEBUG trap of the next stage, the stage before it is already collected.
        if (p.k > 0 and !p.debugged and !p.ending and p.spawned) {
            // The process's status takes its slot once the pipeline reaps it.
            p.spawned = false;
            try p.statuses.append(sh.alloc(), 0);
            p.input = &p.stages.items[p.stages.items.len - 1].pipe.in;
        } else if (p.k > 0 and !p.debugged and !p.ending) {
            if (p.out) |o| if (jobs.hold(sh, o)) return;
            try p.statuses.append(sh.alloc(), sh.stageStatus(p));
            assert(p.statuses.items.len > 0);
            if (p.input) |i| jobs.closeReader(i);
            if (p.input) |i| try overflow(p, i);
            if (p.input) |i| sh.brokenPipe(p, i);
            if (p.input) |i| sh.freeIn(i);
            p.input = null;
            if (p.out) |o| {
                const data = try ownRaw(sh.gpa, &o.data);
                const overflowed = o.overflowed;
                sh.gpa.destroy(o);
                p.out = null;
                const i = try sh.gpa.create(In);
                i.* = .{ .data = data, .pipe = true, .overflowed = overflowed };
                p.input = i;
            }
        }
        if (p.k == p.cmds.len) {
            p.ending = true;
            if (try sh.reapStages(p)) return;
            sh.pipestatus.clearRetainingCapacity();
            try sh.pipestatus.appendSlice(sh.gpa, p.statuses.items);
            var status = p.statuses.items[p.statuses.items.len - 1];
            if (sh.env.options.pipefail) for (p.statuses.items) |st| {
                if (st != 0) status = st;
            };
            sh.status = status;
            return sh.pop();
        }
        const cmd = &p.cmds[p.k];
        const last = p.k + 1 == p.cmds.len;
        // bash's execute_simple_command runs the DEBUG trap before it forks a stage.
        const forks = !(last and sh.env.options.lastpipe);
        if (forks and cmd.kind == .simple and !p.debugged) {
            p.debugged = true;
            if (try sh.debugTrap(cmd)) return;
        }
        p.debugged = false;
        p.k += 1;
        if (!last and sh.kernel != null and (cmd.kind != .simple or sh.parksMidStream(cmd))) {
            if (try sh.spawnStage(p, cmd)) return;
        }
        if (!last) {
            const o = try sh.gpa.create(Out);
            const bound: u32 = if (cmd.kind == .simple) pipe_limit else loop_pipe_limit;
            const limit = @min(sh.pipeCap(), bound);
            o.* = .{ .kind = .capture, .pipe = true, .limit = limit };
            headReader(o, &p.cmds[p.k]);
            p.out = o;
        }
        const out = p.out;
        const in = p.input;
        const group_sig = p.group_sig;
        if (forks) {
            const saved = try sh.enterSubshell();
            sh.setSignal(group_sig);
            sh.debug_ran = cmd.kind == .simple and sh.env.traps[trap_debug] != null;
            const uncounted = cmd.kind == .subshell and cmd.redirects.len == 0;
            if (uncounted) sh.subshell -= 1;
            try sh.push(.{ .subshell = .{ .saved = saved, .uncounted = uncounted } });
        } else {
            p.saved = sh.env.fds[0..3].*;
        }
        p = undefined;
        if (in) |i| sh.env.fds[0] = .{ .in = i };
        if (out) |o| {
            sh.env.fds[1] = .{ .out = o };
            if (cmd.next == .pipe_both) sh.env.fds[2] = .{ .out = o };
        }
        sh.bad_assign = false;
        try sh.push(.{ .exec = .{ .cmd = cmd } });
    }
    /// Starts the stage `cmd`, compound or a tool that `parksMidStream`, as a process that writes a
    /// pipe to the next stage, and waits while it runs until it parks, waits or ends. Returns
    /// false when the run holds no room for another process or pipe, and the shell runs the
    /// stage itself.
    fn spawnStage(sh: *Shell, p: *Pipeline, cmd: *const Command) Error!bool {
        assert(p.k < p.cmds.len);
        assert(p.k > 0);
        const pipe = try jobs.openPipe(sh, @min(sh.pipeCap(), pipe_limit)) orelse return false;
        headReader(&pipe.out, &p.cmds[p.k]);
        const proc = try jobs.spawnStage(sh, cmd, p.input, pipe) orelse {
            jobs.closePipe(sh, pipe);
            return false;
        };
        proc.sh.setSignal(p.group_sig);
        // The pipeline ran the DEBUG trap of a simple stage before the fork, as bash does.
        proc.sh.debug_ran = cmd.kind == .simple and proc.sh.env.traps[trap_debug] != null;
        try p.stages.append(sh.alloc(), .{
            .pid = proc.pid,
            .slot = p.k - 1,
            .pipe = pipe,
            .input = p.input,
        });
        p.input = null;
        p.spawned = true;
        _ = jobs.feed(sh, pipe);
        return true;
    }

    /// Whether the simple command `cmd` names a tool that parks on a full or empty pipe
    /// mid-stream, by a literal name that no function takes. `head`, `tail`, `wc` and `grep`
    /// park only on standard input, so they qualify when their words name no file.
    fn parksMidStream(sh: *Shell, cmd: *const Command) bool {
        assert(cmd.kind == .simple);
        const words = cmd.kind.simple;
        const writers = [_]Bytes{ "cat", "seq", "yes" };
        for (words, 0..) |w, at| {
            if (assignEq(w.raw) != null) continue;
            if (sh.env.functions.contains(w.raw)) return false;
            for (writers) |name| if (std.mem.eql(u8, w.raw, name)) return true;
            const greps = std.mem.eql(u8, w.raw, "grep") or std.mem.eql(u8, w.raw, "egrep") or
                std.mem.eql(u8, w.raw, "fgrep");
            const ends = std.mem.eql(u8, w.raw, "head") or std.mem.eql(u8, w.raw, "tail");
            const valued: Bytes = if (greps) "efmABCdD" else if (ends)
                "ncs"
            else if (std.mem.eql(u8, w.raw, "wc")) "" else return false;
            return readsInputAlone(words[at + 1 ..], valued, greps);
        }
        return false;
    }

    /// Whether the operands in `words` name no file, as their literal text shows: `-` or
    /// none, and for `grep` one pattern unless `-e` or `-f` gives it. The letters in
    /// `valued` take the next word as their value. A recursive `grep` reads files.
    fn readsInputAlone(words: []const syntax.Word, valued: Bytes, greps: bool) bool {
        assert(valued.len <= 8);
        var operands: u32 = 0;
        var pattern = !greps;
        var skip = false;
        var done = false;
        for (words) |w| {
            const raw = w.raw;
            if (skip) {
                skip = false;
                continue;
            }
            if (done or raw.len < 2 or raw[0] != '-') {
                operands += @intFromBool(!std.mem.eql(u8, raw, "-"));
                continue;
            }
            if (std.mem.eql(u8, raw, "--")) {
                done = true;
                continue;
            }
            // A long option without `=` may take the next word, and `--files0-from` names a file.
            if (raw[1] == '-') {
                if (std.mem.findScalar(u8, raw, '=') == null) return false;
                if (std.mem.startsWith(u8, raw, "--files0")) return false;
                continue;
            }
            for (raw[1..], 1..) |c, i| {
                if (greps and (c == 'r' or c == 'R')) return false;
                if (std.mem.findScalar(u8, valued, c) == null) continue;
                pattern = pattern or c == 'e' or c == 'f';
                skip = i + 1 == raw.len;
                break;
            }
        }
        return operands <= @intFromBool(!pattern);
    }

    /// Reaps the pipeline's stages that run as processes, in order, and sets their statuses.
    /// Returns true while one still runs. Fails the run at its memory bound when a stage
    /// read every byte of a pipe whose writer stopped at its bound, as `overflow` does.
    fn reapStages(sh: *Shell, p: *Pipeline) Error!bool {
        assert(p.ending);
        assert(p.statuses.items.len == p.cmds.len);
        for (p.stages.items) |*st| {
            if (st.pid == 0) continue;
            p.statuses.items[st.slot] = jobs.reapStage(sh, st.pid) orelse return true;
            st.pid = 0;
        }
        var overflowed = false;
        for (p.stages.items) |st| {
            const i = st.input orelse continue;
            jobs.closeReader(i);
            if (i.overflowed and i.pos >= i.data.len) overflowed = true;
        }
        sh.dropStages(p);
        if (overflowed) return error.OutOfMemory;
        return false;
    }

    /// Frees the inputs and pipes of a pipeline's stages that run as processes, which the
    /// caller reaped or ends with the run.
    fn dropStages(sh: *Shell, p: *Pipeline) void {
        for (p.stages.items) |st| if (st.input) |i| sh.freeIn(i);
        if (sh.kernel != null) for (p.stages.items) |st| jobs.closePipe(sh, st.pipe);
        p.stages.clearRetainingCapacity();
    }

    /// Frees the stage inputs of every pipeline frame before the kernel frees the processes
    /// that read them and the pipes, as the run ends.
    pub fn releaseStages(sh: *Shell) void {
        for (sh.frames.items) |*f| if (f.kind == .pipeline) {
            const p = &f.kind.pipeline;
            for (p.stages.items) |st| if (st.input) |i| sh.freeIn(i);
            p.stages.clearRetainingCapacity();
            // A shared input is a stage's pipe, which the kernel frees.
            if (p.input) |i| if (i.shared) {
                p.input = null;
            };
        };
    }

    fn execAt(sh: *Shell, index: u32) *Exec {
        assert(index < sh.frames.items.len);
        assert(sh.frames.items[index].kind == .exec);
        return &sh.frames.items[index].kind.exec;
    }

    fn stepExec(sh: *Shell, index: u32) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const x = sh.execAt(index);
        switch (x.phase) {
            0 => {
                // A redirection from an endless device marks the command before it runs.
                sh.endless = false;
                x.pending = try sh.collect(x.cmd);
                x.redirect_subs = try redirectSubs(sh.alloc(), x.cmd);
                x.phase = 1;
                // The trap pushes a frame, which can move the frames and `x` with them.
                const debugged = try sh.debugTrap(x.cmd);
                sh.execAt(index).debugged = debugged;
            },
            1 => {
                if (x.debugged) {
                    x.debugged = false;
                    switch (sh.debugVerdict()) {
                        .run => {},
                        .skip => return sh.finish(0),
                        .ret => return,
                    }
                }
                // A compound command opens its redirections before it expands its words, as
                // bash's execute_command_internal does.
                const compound = x.cmd.kind != .simple;
                if (compound and !x.redirected and x.next_sub == x.redirect_subs) {
                    x.redirected = true;
                    sh.line = sh.commandLine(x.cmd.line);
                    for (x.cmd.redirects) |r| try sh.redirect(index, r);
                }
                if (x.next_sub < x.pending.len) {
                    const raw = x.pending[x.next_sub];
                    x.next_sub += 1;
                    if (raw[0] == '>' and sh.kernel != null) return sh.startOutSub(index, raw);
                    if (raw[0] == '<' and sh.kernel != null) return sh.startInSub(index, raw);
                    return sh.startCapture(index, raw);
                }
                x.phase = 2;
                sh.line = sh.commandLine(x.cmd.line);
                // bash's SET_LINE_NUMBER keeps the line of these for the ERR trap.
                const counted = switch (x.cmd.kind) {
                    .simple, .subshell, .arith, .cond => true,
                    else => false,
                };
                if (counted and !sh.in_err) sh.err_line = sh.line;
                if (x.cmd.kind == .simple) try sh.expandSimple(index);
                const y = sh.execAt(index);
                if (!y.redirected) for (y.cmd.redirects) |r| sh.redirect(index, r) catch |e| {
                    // A program's redirections expand in the child bash forks, whose fatal
                    // error ends only the child, with status 127.
                    if (e != error.Fatal or !sh.runsProgram(y.argv orelse &.{})) return e;
                    return sh.finish(127);
                };
                x.phase = 3;
                if (jobs.readBlocks(sh, x.cmd, sh.execAt(index).argv)) return;
                if (jobs.writeBlocks(sh)) return;
                x.phase = 4;
                return sh.begin(index);
            },
            3 => {
                if (jobs.interrupted(sh)) |status| return sh.finish(status);
                if (jobs.readBlocks(sh, x.cmd, sh.execAt(index).argv)) return;
                if (jobs.writeBlocks(sh)) return;
                x.phase = 4;
                return sh.begin(index);
            },
            5 => {
                const r = x.parked.?;
                x.parked = null;
                sh.temp.end_index = r.mark;
                sh.resuming = r;
                defer sh.resuming = null;
                errdefer sh.parking = null;
                const status = try r.tool(sh, r.argv);
                if (sh.park(index, r.mark)) return;
                return sh.finish(try sh.checkToolWrite(r.argv[0], status));
            },
            else => return sh.resume_(index),
        }
    }

    /// Whether the tool of the exec frame at `index` parked on a pipe, which leaves the frame
    /// to call it again in phase 5 with its progress. Each call starts from the scratch
    /// `mark` the first call started from, so a tool that parks many times keeps no more
    /// scratch than one call takes. A parked record holds no slice the call allocated.
    fn park(sh: *Shell, index: u32, mark: u32) bool {
        assert(index < sh.frames.items.len);
        assert(mark <= sh.temp.end_index);
        var r = sh.parking orelse return false;
        assert(sh.proc.?.state != .run);
        sh.parking = null;
        r.mark = mark;
        const x = sh.execAt(index);
        x.parked = r;
        x.phase = 5;
        return true;
    }

    /// The progress `tool` parked with, or null for a fresh call.
    pub fn unpark(sh: *Shell, tool: builtins.Tool) ?Resume {
        const r = sh.resuming orelse return null;
        assert(r.tool == tool);
        sh.resuming = null;
        return r;
    }

    /// Counts the command substitutions in a command's redirections.
    fn redirectSubs(a: Allocator, cmd: *const Command) Error!u32 {
        assert(cmd.redirects.len <= max_len);
        var list: std.ArrayList(Bytes) = .empty;
        for (cmd.redirects) |r| {
            try scanSubs(a, r.target.raw, &list, false);
            if (r.heredoc) |h| if (!h.quoted) try scanSubs(a, h.body, &list, true);
        }
        assert(list.items.len <= max_len);
        return @intCast(list.items.len);
    }

    /// Lists the command substitutions in the words a command expands before it runs.
    fn collect(sh: *Shell, cmd: *const Command) Error![]const Bytes {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const a = sh.alloc();
        var list: std.ArrayList(Bytes) = .empty;
        for (cmd.redirects) |r| {
            try scanSubs(a, r.target.raw, &list, false);
            if (r.heredoc) |h| if (!h.quoted) try scanSubs(a, h.body, &list, true);
        }
        switch (cmd.kind) {
            .simple => |words| for (words) |w| try scanSubs(a, w.raw, &list, false),
            .@"for" => |f| if (f.words) |words| for (words) |w| try scanSubs(
                a,
                w.raw,
                &list,
                false,
            ),
            .case => |c| {
                try scanSubs(a, c.word.raw, &list, false);
                for (c.items) |item| for (item.patterns) |w| try scanSubs(a, w.raw, &list, false);
            },
            .cond => |tokens| for (tokens) |t| if (!t.op) try scanSubs(a, t.word.raw, &list, false),
            .arith => |text| try scanSubs(a, text, &list, true),
            .arith_for => |f| for ([_]Bytes{ f.init, f.cond, f.step }) |t| try scanSubs(
                a,
                t,
                &list,
                true,
            ),
            else => {},
        }
        return list.items;
    }

    /// Whether a backquoted substitution stands inside double quotes in a word of the
    /// command at frame `index`.
    fn tickQuoted(sh: *Shell, index: u32, raw: Bytes) bool {
        assert(raw.len > 0);
        assert(index < sh.frames.items.len);
        const f = sh.frames.items[index];
        if (f.kind != .exec) return false;
        const cmd = f.kind.exec.cmd;
        const at = @intFromPtr(raw.ptr);
        const words: []const Word = switch (cmd.kind) {
            .simple => |w| w,
            .@"for" => |l| l.words orelse &.{},
            else => &.{},
        };
        for (words) |w| {
            const first = @intFromPtr(w.raw.ptr);
            if (at < first or at >= first + w.raw.len) continue;
            return quotedAt(w.raw, @intCast(at - first));
        }
        return false;
    }

    /// Opens the pipe of `>(cmd)` as `/dev/fd/N` for the command, whose end starts `cmd`
    /// reading what it wrote, as a process of its own.
    fn startOutSub(sh: *Shell, index: u32, raw: Bytes) Error!void {
        assert(raw.len >= 3);
        assert(sh.kernel != null);
        var fd: u32 = 63;
        while (fd > 10 and sh.env.fds[fd] != null) fd -= 1;
        const o = try sh.gpa.create(Out);
        o.* = .{ .kind = .capture };
        const x = sh.execAt(index);
        x.outsubs.append(sh.alloc(), .{ .text = raw[2 .. raw.len - 1], .out = o }) catch |e| {
            sh.gpa.destroy(o);
            return e;
        };
        try sh.setFd(index, fd, .{ .out = o });
        const name = try sh.alloc().print("/dev/fd/{d}", .{fd});
        try x.subs.append(sh.alloc(), .{ .at = @intFromPtr(raw.ptr), .text = name, .src = raw });
        assert(fd < max_fd);
    }

    /// Starts the command of `<(cmd)` beside the shell, on a pipe that `/dev/fd/N` names.
    fn startInSub(sh: *Shell, index: u32, raw: Bytes) Error!void {
        assert(raw.len >= 3);
        assert(sh.kernel != null);
        var fd: u32 = 63;
        while (fd > 10 and sh.env.fds[fd] != null) fd -= 1;
        const pipe = try jobs.spawnReader(sh, raw[2 .. raw.len - 1]);
        try sh.setFd(index, fd, .{ .in = &pipe.in });
        const name = try sh.alloc().print("/dev/fd/{d}", .{fd});
        const x = sh.execAt(index);
        try x.subs.append(sh.alloc(), .{ .at = @intFromPtr(raw.ptr), .text = name, .src = raw });
        assert(fd < max_fd);
    }

    /// Starts the command of `>(cmd)` on what the command wrote to its pipe.
    fn spawnOutSub(sh: *Shell, o: OutSub) void {
        assert(o.text.len <= max_len);
        assert(sh.kernel != null);
        defer sh.gpa.destroy(o.out);
        const data = o.out.data.toOwnedSlice(sh.gpa) catch return o.out.data.deinit(sh.gpa);
        jobs.spawnText(sh, o.text, data) catch sh.gpa.free(data);
    }

    /// Parses a command substitution in a here-document body, which no parse checked, and
    /// fails the command as bash's parse_comsub does at expansion. bash reads on past the
    /// first `)`, so a body that ends early fails on that `)`.
    fn checkHeredocSub(sh: *Shell, index: u32, raw: Bytes) Error!void {
        assert(raw.len >= 3);
        assert(raw[0] == '$');
        const cmd = sh.execAt(index).cmd;
        const at = @intFromPtr(raw.ptr);
        const doc = for (cmd.redirects) |r| {
            const h = r.heredoc orelse continue;
            const base = @intFromPtr(h.body.ptr);
            if (at >= base and at + raw.len <= base + h.body.len) break h;
        } else return;
        const a = sh.alloc();
        const body = raw[2 .. raw.len - 1];
        var p = syntax.Parser.init(a, body);
        p.nested = true;
        p.extglob = sh.env.options.extglob;
        for (0..body.len + 2) |_| {
            const cmds = p.next() catch |e| {
                if (e != error.Syntax) return e;
                break;
            };
            if (cmds == null) return;
        } else return;
        const token = if (p.failure.eof) ")" else p.failure.token;
        const from: u32 = @intCast(at + 2 - @intFromPtr(doc.body.ptr));
        const end = std.mem.findScalarPos(u8, doc.body, from, '\n') orelse doc.body.len;
        const before = std.mem.countScalar(u8, doc.body[0..from], '\n');
        const line = sh.commandLine(cmd.line) + 1 + @as(u32, @intCast(before));
        const name = sh.env.arg0;
        const text = try a.print(
            "{s}: command substitution: line {d}: syntax error near unexpected token `{s}'\n" ++
                "{s}: command substitution: line {d}: `{s}'\n",
            .{ name, line, token, name, line, doc.body[from..end] },
        );
        try sh.write(2, text);
        return error.Discard;
    }

    fn startCapture(sh: *Shell, index: u32, raw: Bytes) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const a = sh.alloc();
        if (raw[0] == '$' and raw[1] == '{') return sh.startFunsub(index, raw);
        if (raw[0] == '$') try sh.checkHeredocSub(index, raw);
        const psub = raw[0] == '<' or raw[0] == '>';
        const text = if (raw[0] == '`') try backtick(
            a,
            raw[1 .. raw.len - 1],
            sh.tickQuoted(index, raw),
        ) else raw[2 .. raw.len - 1];
        const o = try sh.gpa.create(Out);
        o.* = .{ .kind = .capture };
        const saved = sh.enterSubshell() catch |e| {
            sh.gpa.destroy(o);
            return e;
        };
        sh.push(
            .{
                .capture = .{
                    .out = o,
                    .at = @intFromPtr(raw.ptr),
                    .src = raw,
                    .requester = @intCast(index),
                    .saved = saved,
                    .psub = psub,
                },
            },
        ) catch |e| {
            sh.restore(saved);
            sh.gpa.destroy(o);
            return e;
        };
        if (raw[0] != '>') sh.env.fds[1] = .{ .out = o };
        // A process substitution runs asynchronously, so `trap -p` lists none of the traps.
        if (psub) for (&sh.env.inherited) |*t| {
            if (t.*) |old| sh.gpa.free(old);
            t.* = null;
        };
        // A substitution stays in the shell's process group, so under job control it
        // ignores the terminal stop signals, and without it a process substitution is an
        // asynchronous list that ignores SIGINT and SIGQUIT.
        if (saved.options.monitor) sh.env.tty_ignored = true;
        if (psub and !saved.options.monitor) sh.env.async_ignored |= (1 << 2) | (1 << 3);
        // A command substitution keeps set -e only under inherit_errexit or POSIX mode.
        const keeps = sh.env.options.inherit_errexit or sh.env.options.posix;
        if (!psub and !keeps) sh.env.options.errexit = false;
        try sh.pushProgram(text, .sub);
    }
    /// Starts `${ cmd; }` or `${| cmd; }` in the shell itself, with a function's scope for
    /// `local` and, for the second, a local REPLY (bash 5.3's function_substitute).
    fn startFunsub(sh: *Shell, index: u32, raw: Bytes) Error!void {
        assert(raw.len >= 4);
        assert(index < sh.frames.items.len);
        const reply = raw[2] == '|';
        const text = raw[if (reply) 3 else 2 .. raw.len - 1];
        const o = try sh.gpa.create(Out);
        const box = sh.gpa.create(Env) catch |e| {
            sh.gpa.destroy(o);
            return e;
        };
        o.* = .{ .kind = .capture };
        box.* = sh.env;
        const capture: Capture = .{
            .out = o,
            .at = @intFromPtr(raw.ptr),
            .src = raw,
            .requester = @intCast(index),
            .saved = box,
            .funsub = true,
            .reply = reply,
            .fd1 = sh.env.fds[1],
        };
        sh.push(.{ .capture = capture }) catch |e| {
            sh.gpa.destroy(box);
            sh.gpa.destroy(o);
            return e;
        };
        sh.env.vars.enter();
        if (reply) {
            _ = try sh.env.vars.local("REPLY");
        } else sh.env.fds[1] = .{ .out = o };
        try sh.pushProgram(text, .sub);
    }

    fn leaveExec(sh: *Shell, x: *Exec) void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        if (!x.keep_fds) {
            var k = x.saved.items.len;
            while (k > 0) {
                k -= 1;
                switch (x.saved.items[k]) {
                    .fd => |s| sh.env.fds[s.fd] = s.open,
                    .cond => {},
                }
            }
            for (x.owned.items) |o| sh.freeOpen(o);
        } else for (x.owned.items) |o| sh.persist.append(sh.gpa, o) catch sh.freeOpen(o);
        if (x.scoped) sh.env.vars.leave();
        if (isLoop(x.cmd) and x.phase >= 4) sh.loops -|= 1;
    }

    fn setFd(sh: *Shell, index: u32, fd: u32, open: ?Open) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        // Closing a descriptor past the table closes nothing, as close(2) of one never opened.
        if (fd >= max_fd and open == null) return;
        if (fd >= max_fd) {
            sh.report("{d}: Bad file descriptor", .{fd});
            return error.Redirect;
        }
        const x = sh.execAt(index);
        try x.saved.append(sh.alloc(), .{ .fd = .{ .fd = fd, .open = sh.env.fds[fd] } });
        sh.env.fds[fd] = open;
    }

    fn own(sh: *Shell, index: u32, open: Open) Error!Open {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const x = sh.execAt(index);
        try x.owned.append(sh.alloc(), open);
        return open;
    }

    fn newIn(sh: *Shell, index: u32, data: Bytes) Error!*In {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        // A raw copy skips the fill of a buffer that the copy overwrites at once.
        const copy = if (data.len == 0) "" else try reserve(sh.gpa, data.len);
        if (data.len > 0) @memcpy(@constCast(copy), data);
        return sh.adoptIn(index, copy);
    }

    /// Wraps `data`, empty or from `reserve` on the shell's allocator, in an input that owns
    /// it from here on, also when this fails.
    fn adoptIn(sh: *Shell, index: u32, data: Bytes) Error!*In {
        assert(sh.frames.items.len <= max_frames);
        assert(index < sh.frames.items.len);
        const in = sh.gpa.create(In) catch |e| {
            if (data.len > 0) unreserve(sh.gpa, @constCast(data));
            return e;
        };
        in.* = .{ .data = data };
        _ = try sh.own(index, .{ .in = in });
        return in;
    }

    fn newOut(sh: *Shell, index: u32, kind: @FieldType(Out, "kind"), path: Bytes) Error!*Out {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const o = try sh.gpa.create(Out);
        o.* = .{ .kind = kind, .path = path };
        _ = try sh.own(index, .{ .out = o });
        return o;
    }

    /// Returns the descriptor a `/dev` path names, which a redirection duplicates.
    /// Writes a whole file, or appends to it, as a command's output file. Device paths
    /// name the shell's descriptors.
    pub fn writePath(sh: *Shell, path: Bytes, data: Bytes, append: bool) Error!void {
        assert(sh.frames.items.len <= max_frames);
        // An empty name names no file, as `tee ''` finds.
        if (path.len == 0) return error.NotFound;
        if (std.mem.eql(u8, path, "/dev/null")) return;
        if (devFd(path)) |fd| {
            if (fd >= max_fd) return error.NotFound;
            assert(fd < max_fd);
            return sh.write(fd, data);
        }
        if (sh.isDir(sh.alloc(), path)) return error.IsDirectory;
        _ = try sh.fileOp(if (append) .append else .put, path, data);
    }

    /// The open descriptor that `/dev/fd/N`, `/dev/stdin`, `/dev/stdout` or `/dev/stderr`
    /// names, or null for another path or a closed descriptor.
    pub fn openFd(sh: *Shell, path: Bytes) ?Open {
        assert(sh.frames.items.len <= max_frames);
        assert(path.len <= max_len);
        const fd = devFd(path) orelse return null;
        if (fd >= max_fd) return null;
        return sh.env.fds[fd];
    }

    fn devFd(path: Bytes) ?u32 {
        assert(path.len <= max_len);
        if (std.mem.eql(u8, path, "/dev/stdin")) return 0;
        if (std.mem.eql(u8, path, "/dev/stdout")) return 1;
        if (std.mem.eql(u8, path, "/dev/stderr")) return 2;
        if (std.mem.startsWith(
            u8,
            path,
            "/dev/fd/",
        )) return std.fmt.parseInt(u32, path[8..], 10) catch null;
        return null;
    }

    /// Reads a file a command names, including `/dev/null` and `/dev/fd/N`.
    pub fn readPath(sh: *Shell, a: Allocator, path: Bytes) Error!Bytes {
        return sh.sourcePath(a, path, false);
    }

    /// Reads `path` as `readPath` does, but a volume file's bytes stay the volume's, valid
    /// only until the next volume request. A reader that scans a file once skips the copy
    /// and the page faults of fresh scratch.
    pub fn viewPath(sh: *Shell, a: Allocator, path: Bytes) Error!Bytes {
        return sh.sourcePath(a, path, true);
    }

    fn sourcePath(sh: *Shell, a: Allocator, path: Bytes, borrow: bool) Error!Bytes {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        if (path.len == 0) return error.NotFound;
        if (std.mem.eql(u8, path, "/dev/null")) return "";
        if (std.mem.startsWith(u8, path, "/proc/")) return procfs.read(sh, a, path);
        if (std.mem.eql(u8, path, "/etc/passwd")) return etc_passwd;
        // An endless device reads as `device_bytes`, which every bounded reader stops within.
        const random = std.mem.eql(u8, path, "/dev/urandom") or
            std.mem.eql(u8, path, "/dev/random");
        if (random or std.mem.eql(u8, path, "/dev/zero")) {
            const bytes = a.alloc(u8, device_bytes) catch |e| return e;
            sh.endless = true;
            @memset(bytes, 0);
            // The random devices give fixed bytes, since no golden holds what they read.
            var state: u32 = 0x5eed;
            if (random) for (bytes) |*b| {
                state = state *% 1103515245 +% 12345;
                b.* = @truncate(state >> 16);
            };
            return bytes;
        }
        if (devFd(path)) |fd| {
            if (fd >= max_fd) return error.NotFound;
            assert(fd < max_fd);
            const open = sh.env.fds[fd] orelse return error.NotFound;
            const in = switch (open) {
                .in => |i| i,
                .both => |b| b.in,
                .out => return "",
            };
            const rest = in.data[@min(in.pos, in.data.len)..];
            in.pos = @intCast(in.data.len);
            return rest;
        }
        // A file reads in one request. A failed read asks whether the path is a directory,
        // which also covers the system directories that `stat` shows outside the volume.
        const read = if (borrow) sh.fileOp(.read, path, "") else sh.readFile(a, path);
        return read catch |err| {
            if (sh.isDir(a, path)) return error.IsDirectory;
            return err;
        };
    }

    fn redirectTarget(sh: *Shell, index: u32, r: syntax.Redirect) Error!Bytes {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const a = sh.alloc();
        const x = sh.execAt(index);
        const subs = x.subs.items;
        const list = try expand.fields(sh, a, subs, &.{r.target});
        if (list.len != 1) {
            sh.report("{s}: ambiguous redirect", .{r.target.raw});
            return error.Redirect;
        }
        return list[0];
    }

    fn redirect(sh: *Shell, index: u32, r: syntax.Redirect) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const a = sh.alloc();
        const reads = switch (r.op) {
            .read, .dup_in, .heredoc, .herestring, .read_write => true,
            else => false,
        };
        var fd: u32 = r.fd orelse @intFromBool(!reads);
        if (r.fd_var) |name| {
            fd = sh.freeFd();
            const closing = (r.op == .dup_out or r.op == .dup_in) and std.mem.eql(
                u8,
                r.target.raw,
                "-",
            );
            if (closing) {
                const v = sh.scalar(name) orelse "";
                fd = std.fmt.parseInt(u32, v, 10) catch max_fd;
            } else try sh.setVar(name, .{ .value = try a.print("{d}", .{fd}) });
            sh.execAt(index).keep_fds = true;
        }
        switch (r.op) {
            .heredoc => {
                const h = r.heredoc.?;
                const x = sh.execAt(index);
                const body = if (h.quoted) h.body else try expand.string(
                    sh,
                    a,
                    x.subs.items,
                    h.body,
                    .{ .mode = .heredoc },
                );
                return sh.setFd(index, fd, .{ .in = try sh.newIn(index, body) });
            },
            .herestring => {
                const x = sh.execAt(index);
                const text = try expand.string(sh, a, x.subs.items, r.target.raw, .{});
                const body = try std.mem.concat(a, u8, &.{ text, "\n" });
                return sh.setFd(index, fd, .{ .in = try sh.newIn(index, body) });
            },
            .dup_in, .dup_out => return sh.duplicate(index, fd, r),
            else => {},
        }
        const path = try sh.redirectTarget(index, r);
        return sh.openPath(index, fd, r.op, path);
    }

    fn freeFd(sh: *Shell) u32 {
        assert(sh.frames.items.len <= max_frames);
        var fd: u32 = 10;
        while (fd + 1 < max_fd and sh.env.fds[fd] != null) fd += 1;
        assert(fd < max_fd);
        return fd;
    }

    fn duplicate(sh: *Shell, index: u32, fd: u32, r: syntax.Redirect) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const word = try sh.redirectTarget(index, r);
        if (std.mem.eql(u8, word, "-")) return sh.setFd(index, fd, null);
        const move = word.len > 1 and word[word.len - 1] == '-';
        const digits = if (move) word[0 .. word.len - 1] else word;
        const all_digits = digits.len > 0 and for (digits) |c| {
            if (!std.ascii.isDigit(c)) break false;
        } else true;
        // Digits past the int range name no descriptor (redir.c sets the target to -1).
        const from = std.fmt.parseInt(u32, digits, 10) catch if (all_digits) max_fd else {
            // redir.c sends `>&FILE` and `1>&FILE` to r_err_and_out, as `&>FILE` does.
            const stdout = r.fd_var == null and (r.fd orelse 1) == 1;
            if (r.op == .dup_out and stdout) return sh.openPath(index, 1, .both, word);
            sh.report("{s}: ambiguous redirect", .{r.target.raw});
            return error.Redirect;
        };
        // dup2(2) refuses a descriptor past the table, and bash names the source.
        if (from >= max_fd or fd >= max_fd or sh.env.fds[from] == null) {
            sh.report("{s}: Bad file descriptor", .{digits});
            return error.Redirect;
        }
        const was_closed = sh.env.fds[fd] == null;
        try sh.setFd(index, fd, sh.env.fds[from]);
        if (!move or from == fd) return;
        // bash's redir.c records no undo for the source of a move onto a closed descriptor,
        // so a command the shell runs itself leaves that source closed after it.
        const x = sh.execAt(index);
        const forks = x.cmd.kind == .subshell or
            (x.cmd.kind == .simple and sh.runsProgram(x.argv orelse &.{}));
        if (was_closed and !forks) {
            sh.env.fds[from] = null;
            return;
        }
        try sh.setFd(index, from, null);
    }

    /// The error bash meets opening a path the volume refuses: a path outside the shell's
    /// tree exists only as a directory the runtime shows, so reading it finds nothing, and
    /// a file created in a missing directory is missing too. A file at `/` stays refused.
    fn openError(sh: *Shell, path: Bytes, err: Error, writing: bool) Error {
        assert(path.len > 0);
        assert(sh.frames.items.len <= max_frames);
        if (err != error.Denied) return err;
        const a = sh.alloc();
        if (!writing) return if (sh.exists(a, path)) err else error.NotFound;
        const full = sh.resolve(a, path) catch return err;
        const slash = std.mem.findScalarLast(u8, full, '/') orelse return err;
        if (slash == 0) return err;
        return if (sh.isDir(a, full[0..slash])) err else error.NotFound;
    }

    /// Reports whether opening `path` fails, since open(2) takes the lowest free descriptor,
    /// which `ulimit -n` bounds.
    fn fdsFull(sh: *Shell, path: Bytes) bool {
        assert(sh.frames.items.len <= max_frames);
        const lowest: u32 = for (sh.env.fds, 0..) |o, k| {
            if (o == null) break @intCast(k);
        } else max_fd;
        assert(lowest <= max_fd);
        if (lowest < sh.env.limits.soft[ulimits.nofile]) return false;
        sh.report("{s}: Too many open files", .{path});
        return true;
    }

    /// Opens a file for `<` or `<>`. A directory opens for reading, as open(2) allows,
    /// and its reads fail.
    fn openRead(sh: *Shell, index: u32, fd: u32, op: syntax.RedirectOp, path: Bytes) Error!void {
        assert(op == .read or op == .read_write);
        assert(sh.frames.items.len <= max_frames);
        const a = sh.alloc();
        if (op == .read and sh.isDir(a, path)) {
            const in = try sh.newIn(index, "");
            in.directory = true;
            return sh.setFd(index, fd, .{ .in = in });
        }
        // A volume file reads straight into the input's buffer, which takes it without a copy.
        const plain = !std.mem.startsWith(u8, path, "/dev/") and
            !std.mem.startsWith(u8, path, "/proc/") and !std.mem.eql(u8, path, "/etc/passwd");
        const read = if (plain) sh.readFile(sh.gpa, path) else sh.readPath(a, path);
        const data = read catch |e| blk: {
            const err = if (plain and sh.isDir(a, path)) error.IsDirectory else e;
            if (op == .read_write and err == error.NotFound) break :blk "";
            sh.report("{s}: {s}", .{ path, ioMessage(sh.openError(path, err, false)) });
            return error.Redirect;
        };
        const in = if (plain) try sh.adoptIn(index, data) else try sh.newIn(index, data);
        if (op == .read) return sh.setFd(index, fd, .{ .in = in });
        _ = sh.fileOp(.append, path, "") catch {};
        const o = try sh.newOut(index, .file, try sh.gpa.dupe(u8, path));
        return sh.setFd(index, fd, .{ .both = .{ .in = in, .out = o } });
    }

    fn openPath(sh: *Shell, index: u32, fd: u32, op: syntax.RedirectOp, path: Bytes) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const a = sh.alloc();
        if (sh.env.options.restricted and op != .read) {
            sh.report("{s}: restricted: cannot redirect output", .{path});
            return error.Redirect;
        }
        if (sh.fdsFull(path)) return error.Redirect;
        if (devFd(path)) |from| {
            if (from >= max_fd or sh.env.fds[from] == null) {
                sh.report("{s}: No such file or directory", .{path});
                return error.Redirect;
            }
            try sh.setFd(index, fd, sh.env.fds[from]);
            if (op == .both or op == .both_append) try sh.setFd(index, 2, sh.env.fds[from]);
            return;
        }
        const device = std.mem.eql(u8, path, "/dev/full");
        if (device or std.mem.eql(u8, path, "/dev/null") or std.mem.eql(u8, path, "/dev/tty")) {
            const open: Open = if (op == .read) .{ .in = try sh.newIn(index, "") } else .{
                .out = try sh.newOut(index, if (device) .full else .discard, ""),
            };
            try sh.setFd(index, fd, open);
            if (op == .both or op == .both_append) try sh.setFd(index, 2, open);
            return;
        }
        if (path.len == 0) {
            sh.report(": No such file or directory", .{});
            return error.Redirect;
        }
        if (try jobs.fifo(sh, path) orelse try jobs.reopen(sh, path)) |pipe| {
            if (op == .read) return sh.setFd(index, fd, .{ .in = &pipe.in });
            pipe.opens += 1;
            if (op == .read_write) {
                return sh.setFd(index, fd, .{ .both = .{ .in = &pipe.in, .out = &pipe.out } });
            }
            return sh.setFd(index, fd, .{ .out = &pipe.out });
        }
        if (op == .read or op == .read_write) return sh.openRead(index, fd, op, path);
        if (sh.isDir(a, path)) {
            sh.report("{s}: Is a directory", .{path});
            return error.Redirect;
        }
        const append = op == .append or op == .both_append;
        const clobbers = op == .write or op == .both;
        if (clobbers and sh.env.options.noclobber and sh.exists(a, path)) {
            sh.report("{s}: cannot overwrite existing file", .{path});
            return error.Redirect;
        }
        _ = sh.fileOp(if (append) .append else .put, path, "") catch |e| {
            sh.report("{s}: {s}", .{ path, ioMessage(sh.openError(path, e, true)) });
            return error.Redirect;
        };
        const o = try sh.newOut(index, .file, try sh.gpa.dupe(u8, try sh.resolve(a, path)));
        if (!append) o.offset = 0;
        try sh.setFd(index, fd, .{ .out = o });
        if (op == .both or op == .both_append) try sh.setFd(index, 2, .{ .out = o });
    }

    fn begin(sh: *Shell, index: u32) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const x = sh.execAt(index);
        switch (x.cmd.kind) {
            .simple => return sh.simple(index),
            .group => |body| return sh.push(.{ .list = .{ .cmds = body } }),
            .subshell => |body| {
                const saved = try sh.enterSubshell();
                sh.push(.{ .subshell = .{ .saved = saved, .loops = sh.loops } }) catch |e| {
                    sh.restore(saved);
                    return e;
                };
                sh.loops = 0;
                return sh.push(.{ .list = .{ .cmds = body } });
            },
            .function => |f| return sh.defineFunction(f),
            .cond => |tokens| {
                sh.status = try builtins.condition(sh, x.subs.items, tokens);
                return sh.pop();
            },
            .arith => |text| {
                const expanded = if (expand.plainArith(text)) text else try expand.string(
                    sh,
                    sh.alloc(),
                    x.subs.items,
                    text,
                    .{ .mode = .arith },
                );
                if (sh.env.options.xtrace) try sh.trace(&.{ "((", expanded, "))" });
                sh.arith_label = "((";
                // An assignment to a readonly variable fails `(( ))` without dropping the line.
                const value = sh.arith(sh.alloc(), expanded) catch |e| switch (e) {
                    error.Discard, error.Expansion => {
                        sh.status = 1;
                        return sh.pop();
                    },
                    else => |err| return err,
                };
                sh.status = @intFromBool(value == 0);
                return sh.pop();
            },
            .loop, .@"for", .arith_for => {
                sh.loops += 1;
                return sh.resume_(index);
            },
            .@"if", .case => return sh.resume_(index),
        }
    }

    fn resume_(sh: *Shell, index: u32) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const x = sh.execAt(index);
        switch (x.cmd.kind) {
            .@"if" => |c| return sh.stepIf(index, c.clauses, c.otherwise),
            .loop => |c| return sh.stepLoop(index, c.until, c.cond, c.body),
            .@"for" => return sh.stepFor(index),
            .arith_for => |c| return sh.stepArithFor(index, c.init, c.cond, c.step, c.body),
            .case => |c| return sh.stepCase(index, c.word, c.items),
            else => {
                const exit_after = x.exit_after;
                sh.pop();
                if (exit_after) sh.unwind = .{ .kind = .exit };
            },
        }
    }

    fn stepIf(
        sh: *Shell,
        index: u32,
        clauses: []const syntax.Clause,
        otherwise: ?[]const Command,
    ) Error!void {
        assert(sh.frames.items.len <= max_frames);
        const x = sh.execAt(index);
        switch (x.step) {
            0 => {
                assert(x.index < clauses.len);
                x.step = 1;
                sh.cond += 1;
                return sh.push(.{ .list = .{ .cmds = clauses[x.index].cond } });
            },
            1 => {
                sh.cond -= 1;
                if (sh.status == 0) {
                    x.step = 2;
                    return sh.push(.{ .list = .{ .cmds = clauses[x.index].body } });
                }
                x.index += 1;
                x.step = 0;
                if (x.index < clauses.len) return;
                assert(x.index >= clauses.len);
                if (otherwise) |body| {
                    x.step = 2;
                    return sh.push(.{ .list = .{ .cmds = body } });
                }
                sh.status = 0;
                return sh.pop();
            },
            else => sh.pop(),
        }
    }

    fn stepLoop(
        sh: *Shell,
        index: u32,
        until: bool,
        cond: []const Command,
        body: []const Command,
    ) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const x = sh.execAt(index);
        switch (x.step) {
            0 => {
                x.step = 1;
                sh.cond += 1;
                return sh.push(.{ .list = .{ .cmds = cond } });
            },
            1 => {
                sh.cond -= 1;
                if ((sh.status == 0) == until) {
                    sh.status = @intCast(x.index);
                    return sh.pop();
                }
                x.step = 2;
                return sh.push(.{ .list = .{ .cmds = body } });
            },
            else => {
                x.index = sh.status;
                x.step = 0;
            },
        }
    }

    fn stepFor(sh: *Shell, index: u32) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const x = sh.execAt(index);
        const f = x.cmd.kind.@"for";
        if (x.step == 0) {
            x.step = 1;
            if (!syntax.isName(f.name)) {
                sh.report("`{s}': not a valid identifier", .{f.name});
                const exits = sh.env.options.posix and !sh.env.options.interactive;
                sh.status = if (exits) 2 else 1;
                if (exits) sh.unwind = .{ .kind = .exit };
                return sh.pop();
            }
            if (f.words) |words| {
                x.items = try expand.fields(sh, sh.alloc(), x.subs.items, words);
            } else {
                const list = try sh.alloc().alloc(Bytes, sh.env.positional.items.len);
                for (sh.env.positional.items, list) |p, *o| o.* = try sh.alloc().dupe(u8, p);
                x.items = list;
            }
            if (x.items.len == 0) sh.status = 0;
            x.mark = @intCast(sh.temp.end_index);
            if (f.select) return;
        }
        if (x.step == 2) {
            x.step = 1;
            if (sh.debugVerdict() != .run) return;
            return sh.push(.{ .list = .{ .cmds = f.body } });
        }
        if (f.select) return builtins.selectStep(sh, index);
        const y = sh.execAt(index);
        sh.temp.end_index = y.mark;
        if (y.index >= y.items.len) return sh.pop();
        assert(y.index < y.items.len);
        const item = y.items[y.index];
        y.index += 1;
        const ref = if (sh.env.vars.get(f.name)) |v| v.attrs.nameref else false;
        sh.setVar(f.name, .{ .value = item, .direct = ref }) catch |e| switch (e) {
            error.Readonly => {
                sh.status = 1;
                return sh.pop();
            },
            else => |err| return err,
        };
        if (try sh.debugFor(y.cmd)) {
            sh.execAt(index).step = 2;
            return;
        }
        try sh.push(.{ .list = .{ .cmds = f.body } });
    }

    fn arithText(sh: *Shell, index: u32, text: Bytes) Error!i64 {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const x = sh.execAt(index);
        const expanded = if (expand.plainArith(text)) text else try expand.string(
            sh,
            sh.alloc(),
            x.subs.items,
            text,
            .{ .mode = .arith },
        );
        sh.arith_label = "((";
        return sh.arith(sh.alloc(), expanded);
    }

    fn stepArithFor(
        sh: *Shell,
        index: u32,
        init: Bytes,
        cond: Bytes,
        step_: Bytes,
        body: []const Command,
    ) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const x = sh.execAt(index);
        // The expressions read the line of the `for`, not of the body that ran last.
        sh.line = sh.commandLine(x.cmd.line);
        // Each nonempty expression first runs the DEBUG trap, as bash's eval_arith_for_expr
        // does: steps 0, 1 and 2 run the trap, and 5, 6 and 7 evaluate.
        switch (x.step) {
            0 => {
                x.step = 5;
                x.mark = @intCast(sh.temp.end_index);
                sh.status = 0;
                _ = try sh.debugArith(x.cmd, init);
            },
            5 => {
                x.step = 1;
                if (std.mem.trim(u8, init, " \t\n").len > 0) _ = try sh.arithText(index, init);
            },
            1 => {
                x.step = 6;
                _ = try sh.debugArith(x.cmd, cond);
            },
            6 => {
                if (std.mem.trim(
                    u8,
                    cond,
                    " \t\n",
                ).len > 0 and try sh.arithText(index, cond) == 0) {
                    return sh.pop();
                }
                sh.execAt(index).step = 2;
                return sh.push(.{ .list = .{ .cmds = body } });
            },
            7 => {
                x.step = 1;
                const status = sh.status;
                sh.temp.end_index = x.mark;
                if (std.mem.trim(u8, step_, " \t\n").len > 0) _ = try sh.arithText(index, step_);
                sh.status = status;
            },
            else => {
                x.step = 7;
                _ = try sh.debugArith(x.cmd, step_);
            },
        }
    }

    fn stepCase(
        sh: *Shell,
        index: u32,
        word: syntax.Word,
        items: []const syntax.CaseItem,
    ) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const a = sh.alloc();
        const x = sh.execAt(index);
        if (x.step == 0) {
            const subject = try expand.string(sh, a, x.subs.items, word.raw, .{});
            const list = try a.alloc(Bytes, 1);
            assert(list.len == 1);
            list[0] = subject;
            x.items = list;
            x.step = 1;
            sh.status = 0;
        }
        if (x.step == 2) {
            const item = items[x.index];
            x.index += 1;
            switch (item.next) {
                .stop => return sh.pop(),
                .fall => {
                    if (x.index >= items.len) return sh.pop();
                    return sh.push(.{ .list = .{ .cmds = items[x.index].body } });
                },
                .retest => x.step = 1,
            }
        }
        const subject = x.items[0];
        var i = x.index;
        while (i < items.len) : (i += 1) {
            for (items[i].patterns) |p| {
                const nocase = sh.env.options.nocasematch;
                const f = try expand.field(sh, a, x.subs.items, p.raw, .{ .mode = .pattern });
                const quoted = try expand.quotedOf(a, f);
                const text = f.bytes.items;
                // A plain pattern matches at once. Others compile to the automaton.
                const hit = glob.simple(text, quoted, subject, nocase) orelse try glob.matches(
                    a,
                    try glob.compileIn(a, text, quoted, expand.globMode(sh)),
                    subject,
                    nocase,
                );
                if (!hit) continue;
                const y = sh.execAt(index);
                y.index = i;
                y.step = 2;
                return sh.push(.{ .list = .{ .cmds = items[i].body } });
            }
        }
        sh.pop();
    }
    /// Returns the index of the `=` that makes `raw` an assignment, or null.
    pub fn assignEq(raw: Bytes) ?u32 {
        assert(raw.len <= max_len);
        // Most words hold no `=`, and every assignment does.
        if (std.mem.findScalar(u8, raw, '=') == null) return null;
        var i: u32 = 0;
        while (i < raw.len and (std.ascii.isAlphanumeric(raw[i]) or raw[i] == '_')) i += 1;
        assert(i <= raw.len);
        if (i == 0 or std.ascii.isDigit(raw[0])) return null;
        if (i < raw.len and raw[i] == '[') {
            var depth: u32 = 0;
            while (i < raw.len) {
                if (raw[i] == '[') depth += 1;
                if (raw[i] == ']') {
                    depth -= 1;
                    if (depth == 0) break;
                }
                i = syntax.skipOne(raw, i, false) catch return null;
            }
            if (i >= raw.len) return null;
            i += 1;
        }
        if (i < raw.len and raw[i] == '+') i += 1;
        if (i < raw.len and raw[i] == '=') return i;
        return null;
    }

    pub const AssignMode = struct {
        local: bool = false,
        exported: bool = false,
        /// The value, already expanded, as a declaration builtin expands all operands first.
        value: ?Bytes = null,
        /// Whether a nameref itself receives the value, as `declare -n ref=name` sets it.
        direct: bool = false,
        /// The subscript expands once more, as a declaration builtin parses its operand again.
        again: bool = false,
        /// The operand expanded already, so the subscript expands only the second time.
        expanded: bool = false,
    };

    /// The variable an assignment before a command sets: a nameref puts its target in the
    /// command's environment, unless the target names an element.
    fn tempTarget(sh: *Shell, name: Bytes) Bytes {
        assert(name.len > 0);
        assert(sh.frames.items.len <= max_frames);
        const v = sh.env.vars.get(name) orelse return name;
        if (!v.attrs.nameref or v.attrs.unset) return name;
        const r = sh.resolveRef(name);
        return if (r.key == null) r.name else name;
    }

    /// The name of `NAME[KEY]` and its expanded key, or a null key for a plain name. The key
    /// of a declaration operand expands a second time.
    fn elementKey(
        sh: *Shell,
        subs: []const Sub,
        name: Bytes,
        mode: AssignMode,
    ) Error!struct { name: Bytes, key: ?Bytes } {
        assert(sh.frames.items.len <= max_frames);
        assert(name.len > 0);
        if (name[name.len - 1] != ']') return .{ .name = name, .key = null };
        const a = sh.alloc();
        const open = std.mem.findScalar(u8, name, '[').?;
        // An indexed subscript expands as in double quotes, so `a['2']` keeps its quotes
        // for arithmetic to reject, as bash does.
        const stored = sh.env.vars.get(sh.target(name[0..open]));
        const assoc = stored != null and stored.?.value == .assoc;
        const sub_mode: expand.Mode = if (assoc) .string else .arith;
        const sub = name[open + 1 .. name.len - 1];
        if (sub.len == 0) {
            sh.report("{s}: bad array subscript", .{name});
            return error.Readonly;
        }
        // A declaration builtin's operand loses its quotes as a word before the builtin
        // expands its subscript.
        const first_mode: expand.Mode = if (mode.again) .string else sub_mode;
        const first = if (mode.expanded)
            sub
        else
            try expand.string(sh, a, subs, sub, .{ .mode = first_mode });
        const key = if (mode.again) try sh.runtimeString(a, first, sub_mode) else first;
        return .{ .name = name[0..open], .key = key };
    }

    /// Performs one `name=value`, `name+=value`, `name[key]=value` or `name=(...)`.
    pub fn assignWord(sh: *Shell, subs: []const Sub, raw: Bytes, mode: AssignMode) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const a = sh.alloc();
        const eq = assignEq(raw).?;
        var name = raw[0..eq];
        const append = name[name.len - 1] == '+';
        if (append) name = name[0 .. name.len - 1];
        const split = try sh.elementKey(subs, name, mode);
        name = split.name;
        const key = split.key;
        // An element of a nameref to an element names `arr[0][0]`, which bash refuses.
        if (key != null and !mode.direct) if (sh.resolveRef(name).key) |inner| {
            sh.report("`{s}[{s}]': not a valid identifier", .{ sh.resolveRef(name).name, inner });
            return error.Readonly;
        };
        if (mode.local and key == null) name = sh.tempTarget(name);
        // `NAME+=VALUE` before a command appends to the value outside, as bash's
        // assign_in_env reads it, with arithmetic for an integer variable.
        var prev: ?Bytes = null;
        var integer = false;
        if (mode.local and sh.env.vars.depth > 0 and !sh.env.vars.isLocal(name)) {
            if (sh.env.vars.get(name)) |old| {
                if (old.attrs.readonly) {
                    sh.report("{s}: readonly variable", .{name});
                    return error.Readonly;
                }
                integer = old.attrs.integer;
            }
            if (append and key == null) prev = try sh.current(a, name, null);
            assert(mode.exported);
            try sh.env.vars.bindTemp(name);
        }
        const value_raw = raw[eq + 1 ..];
        assert(value_raw.len <= raw.len);
        const parens = value_raw.len >= 2 and value_raw[0] == '(' and
            value_raw[value_raw.len - 1] == ')';
        if (parens and key != null) {
            sh.report("{s}[{s}]: cannot assign list to array member", .{ name, key.? });
            return error.Readonly;
        }
        // An array before a command reaches its environment as the text, as assign_in_env
        // passes it.
        const array = parens and !mode.exported;
        if (array) {
            try sh.arrayAssign(subs, name, value_raw[1 .. value_raw.len - 1], append);
        } else {
            var value = mode.value orelse
                try expand.string(sh, a, subs, value_raw, .{ .assign = true });
            if (prev) |old| value = if (integer)
                try a.print("{d}", .{(try sh.arith(a, old)) +% (try sh.arith(a, value))})
            else
                try std.mem.concat(a, u8, &.{ old, value });
            try sh.setVar(name, .{
                .key = key,
                .value = value,
                .append = append and prev == null,
                .direct = mode.direct,
            });
        }
        if (mode.exported) (try sh.env.vars.ensure(sh.target(name))).attrs.exported = true;
    }

    fn arrayAssign(
        sh: *Shell,
        subs: []const Sub,
        name_: Bytes,
        inner: Bytes,
        append: bool,
    ) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const a = sh.alloc();
        const ref = sh.resolveRef(name_);
        // A compound value to a nameref to an element names `arr[2]` as an array.
        if (ref.key) |key| {
            sh.report("`{s}[{s}]': not a valid identifier", .{ ref.name, key });
            return error.Readonly;
        }
        const name = ref.name;
        if (sh.env.vars.get(name)) |old| if (old.attrs.readonly) {
            sh.report("{s}: readonly variable", .{name});
            return error.Readonly;
        };
        var raws: std.ArrayList(Bytes) = .empty;
        var lex: syntax.Lexer = .{ .src = inner, .arena = a };
        for (0..inner.len + 1) |_| {
            const tok = try lex.next();
            if (tok.tag == .eof) break;
            if (tok.tag == .word) try raws.append(a, tok.text);
        }
        const values = try sh.arrayValues(subs, raws.items);
        const v = try sh.env.vars.ensure(name);
        // bash reads an associative element's old value for `[k]+=` after `m=(...)` clears.
        const prior = if (!append and v.value == .assoc) try copyPairs(a, v) else &.{};
        if (!append) try sh.env.vars.clearArray(v);
        if (v.value == .scalar) try sh.env.vars.toIndexed(v);
        var next: i64 = if (v.value == .indexed) vars.after(v.value.indexed.items) else 0;
        const subscripted = for (values) |item| {
            if (item.key != null) break true;
        } else false;
        var k: u32 = 0;
        while (k < values.len) : (k += 1) {
            const item = values[k];
            if (v.value == .assoc) {
                // Pairs without subscripts are key and value only when no element has one.
                if (item.key == null and subscripted) {
                    const msg = "{s}: {s}: must use subscript when assigning associative array";
                    sh.report(msg, .{ name, item.value });
                    return error.Readonly;
                }
                const key = item.key orelse blk: {
                    k += 1;
                    break :blk item.value;
                };
                const value = blk: {
                    if (item.key != null) break :blk item.value;
                    assert(item.key == null);
                    break :blk if (k < values.len) values[k].value else "";
                };
                // `[k]+=w` appends to the element, as in an indexed array.
                const adds = item.append and item.key != null;
                const old = if (!adds) "" else if (!append) pairValue(prior, key) orelse
                    "" else try sh.current(a, name, key);
                const joined = try std.mem.concat(a, u8, &.{ old, value });
                try sh.env.vars.setKey(v, key, try sh.transform(v.attrs, joined));
                continue;
            }
            if (item.key) |key| {
                next = try sh.arith(a, key);
                if (next < 0) next +%= vars.after(v.value.indexed.items);
            }
            const old = if (item.append) try sh.current(
                a,
                name,
                try a.print("{d}", .{next}),
            ) else "";
            const joined = if (v.attrs.integer and item.append)
                try a.print("{d}", .{(try sh.arith(a, old)) +% try sh.arith(a, item.value)})
            else
                try std.mem.concat(a, u8, &.{ old, item.value });
            try sh.env.vars.setIndex(v, next, try sh.transform(v.attrs, joined));
            next +%= 1;
        }
    }

    /// Sets `$_` to a command's last argument after the command, as bash's bind_lastarg
    /// does. The update drops the export attribute.
    fn bindLast(sh: *Shell, value: Bytes) void {
        assert(sh.frames.items.len <= max_frames);
        assert(value.len <= std.math.maxInt(u32));
        // A plain `$_` takes the value with the one lookup that clears its export.
        if (sh.env.vars.getHot(.last)) |v| if (plainScalar(sh, v)) {
            sh.env.vars.setScalar(v, value) catch return;
            v.attrs.exported = false;
            return;
        };
        sh.setPlain("_", value) catch return;
        if (sh.env.vars.get("_")) |v| v.attrs.exported = false;
    }

    /// Sets `name` as `setVar` does, with one lookup when it is a scalar without an
    /// attribute that changes or guards its value. `name` is no special variable.
    fn setPlain(sh: *Shell, name: Bytes, value: Bytes) SetError!void {
        assert(name.len > 0);
        assert(!std.mem.eql(u8, name, "PATH"));
        if (sh.env.vars.get(name)) |v| if (plainScalar(sh, v)) {
            return sh.env.vars.setScalar(v, value);
        };
        return sh.setVar(name, .{ .value = value });
    }

    /// Reports whether `v` is a scalar without an attribute that changes or guards its
    /// value, so `setScalar` sets it as `setVar` would.
    fn plainScalar(sh: *const Shell, v: *const vars.Var) bool {
        assert(sh.frames.items.len <= max_frames);
        const t = v.attrs;
        const guarded = t.readonly or t.integer or t.lower or t.upper or t.capitalize;
        const shaped = t.nameref or t.indexed or t.assoc or v.value != .scalar;
        assert(v.value != .scalar or v.value.scalar.len <= max_len);
        return !guarded and !shaped and !sh.env.options.allexport;
    }

    /// The last argument of a declaration command as `$_` reads it: an assignment's value
    /// expanded, and a word without one as it stands.
    fn declarationLast(sh: *Shell, subs: []const Sub, raw: Bytes) Error!Bytes {
        assert(sh.frames.items.len <= max_frames);
        assert(raw.len <= std.math.maxInt(u32));
        const eq = assignEq(raw) orelse return raw;
        const value = raw[eq + 1 ..];
        // A compound value leaves the name alone in `$_`, as bash's declaration does.
        if (value.len > 0 and value[0] == '(') return std.mem.trimEnd(u8, raw[0..eq], "+");
        const plain = std.mem.findAny(u8, value, "`(") == null;
        if (!plain) return raw;
        const a = sh.alloc();
        const text = try expand.string(sh, a, subs, value, .{ .assign = true });
        return std.mem.concat(a, u8, &.{ raw[0 .. eq + 1], text });
    }

    /// Applies a variable's integer and case attributes to a value it receives.
    fn transform(sh: *Shell, attrs: vars.Attrs, value: Bytes) Error!Bytes {
        assert(sh.frames.items.len <= max_frames);
        const a = sh.alloc();
        const number = if (attrs.integer) try a.print("{d}", .{try sh.arith(a, value)}) else value;
        if (!attrs.upper and !attrs.lower and !attrs.capitalize) return number;
        const copy = try a.dupe(u8, number);
        for (copy, 0..) |*c, i| {
            const up = attrs.upper or (attrs.capitalize and i == 0);
            c.* = if (up) std.ascii.toUpper(c.*) else std.ascii.toLower(c.*);
        }
        assert(copy.len == number.len);
        return copy;
    }

    const Item = struct { key: ?Bytes, value: Bytes, append: bool = false };

    fn arrayValues(sh: *Shell, subs: []const Sub, raws: []const Bytes) Error![]const Item {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const a = sh.alloc();
        var items: std.ArrayList(Item) = .empty;
        for (raws) |raw| {
            if (raw.len > 0 and raw[0] == '[') {
                if (keyed(raw)) |eq| {
                    const close = if (raw[eq - 1] == '+') eq - 2 else eq - 1;
                    const key = try expand.string(sh, a, subs, raw[1..close], .{});
                    const value = try expand.string(
                        sh,
                        a,
                        subs,
                        raw[eq + 1 ..],
                        .{ .assign = true },
                    );
                    try items.append(
                        a,
                        .{ .key = key, .value = value, .append = raw[eq - 1] == '+' },
                    );
                    continue;
                }
            }
            const list = try expand.fields(sh, a, subs, &.{.{ .raw = raw, .line = sh.line }});
            for (list) |f| try items.append(a, .{ .key = null, .value = f });
        }
        return items.items;
    }
    /// Expands a simple command's words, and traces them under `set -x`.
    fn expandSimple(sh: *Shell, index: u32) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const x = sh.execAt(index);
        const words = x.cmd.kind.simple;
        var k: u32 = 0;
        while (k < words.len and assignEq(words[k].raw) != null) k += 1;
        assert(k <= words.len);
        const rest = words[k..];
        // In POSIX mode `command` passes a declaration builtin its assignment words whole.
        var lead: u32 = 0;
        if (sh.env.options.posix and !sh.env.functions.contains("command")) {
            while (lead < rest.len and std.mem.eql(u8, rest[lead].raw, "command")) lead += 1;
        }
        const decl = rest[@min(lead, rest.len)..];
        const declaration = decl.len > 0 and builtins.declaration_names.has(decl[0].raw) and
            !sh.env.functions.contains(decl[0].raw);
        // A function named as a declaration builtin still finds its compound operands
        // assigned, as the parser marked them, and receives their names.
        const shadowed = lead == 0 and decl.len > 0 and
            builtins.declaration_names.has(decl[0].raw) and !declaration;
        const aliased = shadowed or (rest.len > 0 and std.mem.eql(u8, rest[0].raw, "alias") and
            !sh.env.functions.contains("alias"));
        const operands = if (aliased) try sh.aliasArrays(x.subs.items, rest) else rest;
        const argv = if (declaration) try std.mem.concat(sh.alloc(), Bytes, &.{
            try expand.argFields(sh, sh.alloc(), x.subs.items, rest[0..lead]),
            try builtins.declarationArgs(sh, x.subs.items, decl),
        }) else try expand.argFields(sh, sh.alloc(), x.subs.items, operands);
        sh.execAt(index).argv = argv;
        // Without a command, the assignments happen before the redirections, so a failed
        // redirection keeps them and an expansion error stops before opening a file.
        if (argv.len == 0) return sh.assignOnly(index, words[0..k]);
        if (!sh.env.options.xtrace) return;
        for (words[0..k]) |w| try sh.traceAssign(x.subs.items, w.raw);
        try sh.trace(argv);
    }

    /// Assigns each `name=(...)` operand of `alias` as an array and leaves `name` in its
    /// place, as bash's expand_declaration_argument does for every assignment builtin.
    fn aliasArrays(sh: *Shell, subs: []const Sub, words: []const syntax.Word) Error![]syntax.Word {
        assert(words.len > 0);
        assert(sh.frames.items.len <= max_frames);
        const out = try sh.alloc().dupe(syntax.Word, words);
        for (out[1..]) |*w| {
            const eq = assignEq(w.raw) orelse continue;
            const value = w.raw[eq + 1 ..];
            if (value.len < 2 or value[0] != '(' or value[value.len - 1] != ')') continue;
            try sh.assignWord(subs, w.raw, .{});
            w.raw = std.mem.trimEnd(u8, w.raw[0..eq], "+");
        }
        return out;
    }

    fn assignOnly(sh: *Shell, index: u32, assigns: []const syntax.Word) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(index < sh.frames.items.len);
        // The values read the previous status. Then a command substitution's status
        // stays, and a plain assignment sets 0.
        const pending = sh.execAt(index).pending.len;
        for (assigns) |w| {
            const subs = sh.execAt(index).subs.items;
            if (sh.env.options.xtrace) try sh.traceAssign(subs, w.raw);
            sh.assignWord(subs, w.raw, .{}) catch |e| switch (e) {
                // POSIX ends a non-interactive shell after an assignment error, and so does
                // `set -e`, which drops the rest of the line as an expansion error does.
                error.Readonly => return if (sh.env.options.posix)
                    error.Fatal
                else if (sh.env.options.errexit) error.Expansion else error.Discard,
                else => |err| return err,
            };
        }
        if (pending == 0) sh.status = 0;
    }

    fn simple(sh: *Shell, index: u32) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        if (sh.execAt(index).argv == null) try sh.expandSimple(index);
        const x = sh.execAt(index);
        const words = x.cmd.kind.simple;
        var k: u32 = 0;
        while (k < words.len and assignEq(words[k].raw) != null) k += 1;
        assert(k <= words.len);
        const assigns = words[0..k];
        const rest = words[k..];
        const declaration = rest.len > 0 and builtins.declaration_names.has(rest[0].raw) and
            !sh.env.functions.contains(rest[0].raw);
        const argv = x.argv.?;
        if (argv.len == 0) {
            sh.execAt(index).last = "";
            return sh.pop();
        }
        sh.execAt(index).last = if (declaration)
            try sh.declarationLast(x.subs.items, rest[rest.len - 1].raw)
        else
            argv[argv.len - 1];
        if (assigns.len > 0) {
            sh.env.vars.enterTemp();
            sh.execAt(index).scoped = true;
            for (assigns) |w| {
                // A command's environment takes no array element (bash's assign_in_env).
                const name = w.raw[0..assignEq(w.raw).?];
                if (std.mem.findScalar(u8, name, '[') != null) {
                    const shown = std.mem.trimEnd(u8, name, "+");
                    sh.report("`{s}': not a valid identifier", .{shown});
                    continue;
                }
                // Outside POSIX mode, bash reports a readonly name and runs the command.
                sh.assignWord(
                    sh.execAt(index).subs.items,
                    w.raw,
                    .{ .local = true, .exported = true },
                ) catch |e| if (e != error.Readonly or sh.env.options.posix) return e;
            }
        }
        return sh.dispatch(index, argv, .{});
    }

    pub const Lookup = struct { functions: bool = true, builtins: bool = true };

    /// What runs a command name: a builtin, a utility the shell provides, a script on the
    /// volume, a path that names neither, or the host. `dispatch` takes the same branches.
    pub const Reached = enum { function, builtin, utility, script, path, host, missing };

    /// Reports the branch `dispatch` took to a simulation root that declares
    /// `shell_dispatch`, so it can compare `inspect` with execution. No shipped root does.
    /// `name` is the name the command was given, which a remembered path replaces in `argv`.
    fn reached(sh: *const Shell, kind: Reached, name: Bytes, argv: []const Bytes) void {
        assert(argv.len > 0);
        assert(sh.frames.items.len <= max_frames);
        if (comptime @hasDecl(@import("root"), "shell_dispatch")) {
            @import("root").shell_dispatch.reached(kind, name, argv[1..]);
        }
    }

    /// The branch `external` takes for `name` with no function of that name, with the
    /// volume, PATH and working directory as they are now. It runs nothing and changes no
    /// state but the scratch.
    pub fn classify(sh: *Shell, name: Bytes) Error!Reached {
        assert(sh.frames.items.len <= max_frames);
        assert(name.len <= max_len);
        if (name.len == 0) return .missing;
        const slash = std.mem.findScalar(u8, name, '/') != null;
        if (!slash and !completion.disabled(sh, name) and builtins.find(name) != null) {
            return .builtin;
        }
        if (isShell(name)) return .utility;
        const a = sh.alloc();
        if (slash) {
            if (sh.isDir(a, name)) return .path;
            if (sh.stat(a, name)) |st| if (st.meta.mode & 0o111 == 0) return .path;
            const full = try sh.resolve(a, name);
            if (!sh.systemUtility(full) and sh.exists(a, name)) return .script;
            const base = name[(std.mem.findScalarLast(u8, name, '/') orelse 0) + 1 ..];
            const work = std.mem.startsWith(u8, name, "/work/");
            return if (!work and base.len > 0 and sh.provides(base)) .utility else .path;
        }
        if (try sh.lookPath(a, name)) |found| {
            if (found.script) return .script;
            if (builtins.findRunner(name) != null or builtins.findTool(name) != null) {
                return .utility;
            }
            if (utils.stream(name)) return .utility;
        }
        return if (sh.host != null) .host else .missing;
    }

    /// Runs the utility of `argv` on this shell until its first read of standard input,
    /// write to standard output or volume request, and reports whether it got there. A
    /// utility that ends with a nonzero status before any of them rejected its arguments, as
    /// an unsupported option is. Null for a command that runs other commands. The caller
    /// sets `probe`, a volume that refuses every request, and a captured standard error.
    pub fn probeArguments(sh: *Shell, argv: []const Bytes) Error!?bool {
        assert(argv.len > 0);
        assert(sh.probe);
        // A path to a system utility runs it by its base name, as `runPath` does.
        const slash = std.mem.findScalarLast(u8, argv[0], '/');
        const name = if (slash) |k| argv[0][k + 1 ..] else argv[0];
        if (name.len == 0 or builtins.findRunner(name) != null) return null;
        const named = try sh.alloc().dupe(Bytes, argv);
        named[0] = name;
        sh.probed = false;
        if (builtins.findTool(name)) |tool| {
            const status = tool(sh, named) catch |e| {
                if (sh.probed) return true;
                if (e == error.Limit or e == error.OutOfMemory) return e;
                return false;
            };
            return sh.probed or status == 0;
        }
        if (!utils.stream(name)) return null;
        var args = argv[1..];
        if (std.mem.eql(u8, name, "base64")) if (try outputOperand(sh.alloc(), args)) |o| {
            args = o.rest;
        };
        // As `utility` runs a filter over its file operands, it checks the options before them.
        if (utils.inputFiles(name, args)) |k| args = args[0..k];
        if (std.mem.eql(u8, name, "expr")) if (try sh.exprMatch(args) != null) return true;
        return utils.accepts(name, args);
    }

    /// Runs a command by name: a function, a builtin, a utility, the host or a script.
    pub fn dispatch(sh: *Shell, index: u32, argv: []const Bytes, options: Lookup) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(argv.len > 0);
        const name = argv[0];
        // bash finds a function before it looks at a slash in the name, but POSIX mode finds
        // a special builtin first (execute_cmd.c).
        const special = sh.env.options.posix and builtins.isSpecial(name) and
            !completion.disabled(sh, name);
        const function = if (options.functions and !special) sh.env.functions.get(name) else null;
        if (function) |f| {
            sh.reached(.function, name, argv);
            return sh.callFunction(index, f, argv);
        }
        if (std.mem.findScalar(u8, name, '/') == null) {
            const on = !completion.disabled(sh, name);
            if (options.builtins and on) if (builtins.find(name)) |b| {
                sh.reached(.builtin, name, argv);
                sh.special_error = false;
                sh.bad_write = false;
                const status = try builtins.helpOption(sh, argv) orelse try b(sh, index, argv);
                if (status) |s| {
                    sh.status = sh.checkWrite(name, s);
                    const frames = sh.frames.items;
                    if (frames.len > index and frames[index].kind == .exec) sh.pop();
                    if (options.functions) sh.specialFails(name, s);
                }
                return;
            };
        }
        return sh.external(index, argv);
    }

    /// Reports a command's failed write to /dev/full or a file, as bash's sh_chkwrite does. The
    /// builtin then fails, except pushd and popd, which ignore the status of their listing.
    fn checkWrite(sh: *Shell, name: Bytes, status: u8) u8 {
        assert(sh.frames.items.len <= max_frames);
        assert(name.len > 0);
        const open = sh.env.fds[1] orelse return status;
        const o = switch (open) {
            .out => |o| o,
            .both => |b| b.out,
            .in => {
                if (!sh.bad_write) return status;
                sh.bad_write = false;
                if (status != 0) return status;
                sh.report("{s}: write error: Bad file descriptor", .{name});
                return 1;
            },
        };
        if (!o.failed) return status;
        o.failed = false;
        if (status != 0) return status;
        sh.report("{s}: write error: {s}", .{ name, o.reason });
        const listing = std.mem.eql(u8, name, "pushd") or std.mem.eql(u8, name, "popd");
        return if (listing) 0 else 1;
    }

    /// Reports a tool's failed write to /dev/full or a file as GNU's close_stdout does,
    /// without the shell's prefix, and fails the tool.
    fn checkToolWrite(sh: *Shell, name: Bytes, status: u8) Error!u8 {
        assert(sh.frames.items.len <= max_frames);
        assert(name.len > 0);
        const open = sh.env.fds[1] orelse return status;
        const o = switch (open) {
            .out => |o| o,
            .both => |b| b.out,
            .in => return status,
        };
        if (!o.failed) return status;
        o.failed = false;
        if (status != 0) return status;
        try sh.print(2, "{s}: write error: {s}\n", .{ name, o.reason });
        return 1;
    }

    /// POSIX ends a non-interactive shell when a special builtin fails. bash 5.3 ends it for a
    /// usage error (status 2) unless the status is tested, and for the errors a builtin marks
    /// in `special_error`, such as an assignment to a readonly variable.
    fn specialFails(sh: *Shell, name: Bytes, status: u8) void {
        assert(sh.frames.items.len <= max_frames);
        assert(name.len > 0);
        defer sh.special_error = false;
        if (!sh.env.options.posix or sh.env.options.interactive) return;
        if (status == 0 or !builtins.isSpecial(name) or sh.unwind != null) return;
        if (!sh.special_error and (status != 2 or sh.cond > 0)) return;
        sh.unwind = .{ .kind = .exit };
    }

    /// Runs a command that may push frames: a status ends the command, and null leaves the
    /// frames it pushed to run.
    fn runner(sh: *Shell, index: u32, r: builtins.Builtin, argv: []const Bytes) Error!void {
        assert(argv.len > 0);
        assert(index < sh.frames.items.len);
        if (try r(sh, index, argv)) |status| return sh.finish(status);
    }

    fn finish(sh: *Shell, status: u8) void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        sh.status = status;
        // SIGPIPE ends a program the shell forked, not the shell, which reads its status.
        if (sh.signal == 13 and sh.forkedProgram() != null) {
            sh.signal = 0;
            sh.status = 141;
        }
        sh.pop();
    }

    /// Warns of a locale that a program's assignment names and the C library lacks. With
    /// LC_ALL and LANG unset, the child bash forks calls setlocale with an empty name, which
    /// reads the exported value, and names the empty value it passed. The line is where the
    /// shell read the complete command up to.
    fn localeWarning(sh: *Shell, index: u32) void {
        assert(index < sh.frames.items.len);
        assert(sh.frames.items.len <= max_frames);
        const f = &sh.frames.items[index];
        if (f.kind != .exec or f.kind.exec.cmd.kind != .simple) return;
        if (sh.env.vars.get("LC_ALL")) |v| if (!v.attrs.unset) return;
        if (sh.scalar("LANG")) |lang| if (lang.len > 0) return;
        for (f.kind.exec.cmd.kind.simple) |w| {
            const eq = std.mem.findScalar(u8, w.raw, '=') orelse return;
            const name = w.raw[0..eq];
            if (!syntax.isName(name)) return;
            if (!std.mem.startsWith(u8, name, "LC_") or std.mem.eql(u8, name, "LC_ALL")) continue;
            const value = sh.scalar(name) orelse continue;
            if (knownLocale(value)) continue;
            const saved = sh.line;
            sh.line = sh.readLine();
            sh.report("warning: setlocale: {s}: cannot change locale (): " ++
                "No such file or directory", .{name});
            sh.line = saved;
        }
    }

    /// The line the innermost program's parser reached, as bash's line_number holds it.
    fn readLine(sh: *Shell) u32 {
        assert(sh.frames.items.len <= max_frames);
        var k = sh.frames.items.len;
        while (k > 0) {
            k -= 1;
            const f = &sh.frames.items[k];
            if (f.kind != .program) continue;
            // The newline that ended the command belongs to its last line.
            const lex = &f.kind.program.parser.lex;
            const ended = lex.i > 0 and lex.i <= lex.src.len and lex.src[lex.i - 1] == '\n';
            return lex.line - @intFromBool(ended and lex.line > 1);
        }
        return sh.line;
    }

    /// Whether the C library of the machine the goldens came from has the locale `name`.
    fn knownLocale(name: Bytes) bool {
        assert(name.len <= max_len);
        const known = [_]Bytes{ "", "C", "POSIX", "C.UTF-8", "C.utf8" };
        for (known) |k| if (std.mem.eql(u8, name, k)) return true;
        return false;
    }

    /// Whether the command of `top` is `exec`, whose program takes the shell's place.
    fn replaces(sh: *const Shell, top: *const Frame) bool {
        assert(sh.frames.items.len > 0);
        assert(sh.frames.items.len <= max_frames);
        if (top.kind != .exec) return false;
        const argv = top.kind.exec.argv orelse return false;
        return argv.len > 0 and std.mem.eql(u8, argv[0], "exec");
    }

    /// Whether the file at `path` starts with `#!` naming an interpreter other than a
    /// shell, directly or through `env`.
    fn foreignScript(sh: *Shell, path: Bytes) bool {
        assert(path.len > 0);
        assert(sh.frames.items.len <= max_frames);
        const data = sh.readPath(sh.alloc(), path) catch return false;
        if (!std.mem.startsWith(u8, data, "#!")) return false;
        const end = std.mem.findScalar(u8, data, '\n') orelse data.len;
        var words = std.mem.tokenizeAny(u8, data[2..end], " \t\r");
        const first = words.next() orelse return false;
        const via_env = std.mem.endsWith(u8, first, "/env");
        const program = if (via_env) words.next() orelse first else first;
        return !isShell(program);
    }

    fn isShell(name: Bytes) bool {
        assert(name.len <= max_len);
        const base = if (std.mem.findScalarLast(u8, name, '/')) |s| name[s + 1 ..] else name;
        return std.mem.eql(u8, base, "bash") or std.mem.eql(u8, base, "sh");
    }

    /// Runs a command named by a path: a script on the volume or a utility in a system directory.
    /// `hash -p` records a path without a slash, which names a file here.
    /// `shown` is the name the command was given, which `reached` reports.
    fn runPath(sh: *Shell, index: u32, argv: []const Bytes, shown: Bytes) Error!void {
        assert(argv.len > 0);
        assert(index < sh.frames.items.len);
        const a = sh.alloc();
        const name = argv[0];
        // `hash -p ''` records an empty path, and no file has an empty name.
        if (name.len == 0) {
            sh.reached(.path, shown, argv);
            sh.report(": No such file or directory", .{});
            return sh.finish(127);
        }
        if (sh.isDir(a, name)) {
            sh.reached(.path, shown, argv);
            sh.report("{s}: Is a directory", .{name});
            return sh.finish(126);
        }
        if (sh.stat(a, name)) |st| if (st.meta.mode & 0o111 == 0) {
            sh.reached(.path, shown, argv);
            sh.report("{s}: Permission denied", .{name});
            return sh.finish(126);
        };
        const full = try sh.resolve(a, name);
        if (!sh.systemUtility(full) and sh.exists(a, name)) {
            sh.reached(.script, shown, argv);
            // A script for another interpreter runs where the host has that interpreter.
            if (sh.foreignScript(name) and try sh.callHost(index, argv)) return;
            const args = try a.alloc(Bytes, argv.len);
            assert(args.len == argv.len);
            @memcpy(args, argv);
            return sh.nestedShell(name, args);
        }
        const base = name[(std.mem.findScalarLast(u8, name, '/') orelse 0) + 1 ..];
        if (!std.mem.startsWith(u8, name, "/work/") and base.len > 0 and sh.provides(base)) {
            sh.reached(.utility, shown, argv);
            const copy = try a.alloc(Bytes, argv.len);
            @memcpy(copy, argv);
            copy[0] = base;
            sh.program = if (sh.bare) "" else name;
            sh.bare = false;
            if (isShell(base)) return sh.nestedShell(name, argv[1..]);
            if (builtins.findRunner(base)) |r| return sh.runner(index, r, copy);
            if (builtins.findTool(base)) |tool| return sh.runTool(index, tool, copy);
            return sh.utility(index, copy);
        }
        sh.reached(.path, shown, argv);
        // A name longer than NAME_MAX fails exec with ENAMETOOLONG, which bash reports as 126.
        var parts = std.mem.splitScalar(u8, name, '/');
        while (parts.next()) |part| if (part.len > 255) {
            sh.report("{s}: File name too long", .{name});
            return sh.finish(126);
        };
        sh.report("{s}: No such file or directory", .{name});
        return sh.finish(127);
    }

    fn external(sh: *Shell, index: u32, argv: []const Bytes) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        // bash forks for the command before it searches, so even one not found is a child.
        sh.childEnded();
        const a = sh.alloc();
        const name = argv[0];
        // An empty name runs only by the path `hash -p` recorded for it.
        if (name.len == 0 and try hash.search(sh, name) == null) {
            sh.reached(.missing, name, argv);
            sh.report(": command not found", .{});
            return sh.finish(127);
        }
        sh.localeWarning(index);
        if (isShell(name)) {
            sh.reached(.utility, name, argv);
            const named: Found = .{ .path = name, .script = false };
            const path = std.mem.findScalar(u8, name, '/') != null;
            const found = if (path) named else try sh.lookPath(a, name);
            sh.program = if (found == null or sh.bare) "" else found.?.path;
            sh.bare = false;
            return sh.nestedShell(name, argv[1..]);
        }
        if (std.mem.findScalar(u8, name, '/') != null) {
            if (sh.env.options.restricted) {
                sh.report("{s}: restricted: cannot specify `/' in command names", .{name});
                return sh.finish(1);
            }
            return sh.runPath(index, argv, name);
        }
        if (try hash.search(sh, name)) |path| {
            sh.env.hashed.get(name).?.hits += 1;
            const copy = try a.alloc(Bytes, argv.len);
            @memcpy(copy, argv);
            copy[0] = try a.dupe(u8, path);
            return sh.runPath(index, copy, name);
        }
        if (try sh.lookPath(a, name)) |found| {
            try hash.record(sh, name, found);
            if (found.script) {
                sh.reached(.script, name, argv);
                // A file PATH found without an execute bit runs as bash's does: denied.
                const st = sh.stat(a, found.path);
                if (st != null and st.?.meta.mode & 0o111 == 0) {
                    sh.report("{s}: Permission denied", .{found.path});
                    return sh.finish(126);
                }
                if (sh.foreignScript(found.path) and try sh.callHost(index, argv)) return;
                const args = try a.alloc(Bytes, argv.len);
                @memcpy(args, argv);
                args[0] = found.path;
                return sh.nestedShell(name, args);
            }
            sh.program = if (sh.bare) "" else found.path;
            sh.bare = false;
            const runs = builtins.findRunner(name) != null or builtins.findTool(name) != null;
            if (runs or utils.stream(name)) sh.reached(.utility, name, argv);
            if (builtins.findRunner(name)) |r| return sh.runner(index, r, argv);
            if (builtins.findTool(name)) |tool| return sh.runTool(index, tool, argv);
            if (utils.stream(name)) return sh.utility(index, argv);
        }
        if (try sh.callHost(index, argv)) {
            sh.reached(.host, name, argv);
            return;
        }
        sh.reached(.missing, name, argv);
        return sh.notFound(name);
    }

    /// Runs a tool until it ends or parks on a full or empty pipe.
    fn runTool(sh: *Shell, index: u32, tool: builtins.Tool, argv: []const Bytes) Error!void {
        assert(argv.len > 0);
        assert(sh.parking == null);
        const mark: u32 = @intCast(sh.temp.end_index);
        const status = try tool(sh, argv);
        if (sh.park(index, mark)) return;
        return sh.finish(try sh.checkToolWrite(argv[0], status));
    }

    /// Reports a command PATH did not find and ends it with status 127. bash's
    /// printable_filename quotes a name with unprintable bytes in `$'...'`.
    fn notFound(sh: *Shell, name: Bytes) Error!void {
        assert(name.len > 0);
        assert(name.len <= max_len);
        const unprintable = for (name) |c| {
            if (c < 0x20 or c == 0x7f) break true;
        } else !std.unicode.utf8ValidateSlice(name);
        const shown = if (unprintable) try expand.ansiQuote(sh.alloc(), name) else name;
        sh.report("{s}: command not found", .{shown});
        sh.finish(127);
    }

    /// Where PATH finds a command: a script on the volume, or a command the shell provides.
    /// `dot` holds when a PATH entry before it named the working directory.
    pub const Found = struct { path: Bytes, script: bool, dot: bool = false };

    /// Whether `dir` names the working directory, as bash's same_file compares them.
    pub fn sameDir(sh: *Shell, dir: Bytes) bool {
        assert(dir.len <= max_len);
        assert(sh.env.cwd.len > 0);
        const meta = @import("meta.zig");
        const here = meta.canonical(sh, ".", .all, true) catch return false;
        const there = meta.canonical(sh, if (dir.len == 0) "." else dir, .all, true) catch
            return false;
        if (here != .path or there != .path) return false;
        return std.mem.eql(u8, here.path, there.path);
    }

    /// Searches PATH as bash does. An empty entry, or an unset PATH, names the current
    /// directory. The shell's own commands live in `/usr/bin` and `/bin`.
    /// Every executable file PATH holds for `name`, in order, as bash's user_command_matches
    /// lists them for `type -a`.
    pub fn lookPaths(sh: *Shell, a: Allocator, name: Bytes) Error![]const Bytes {
        assert(sh.frames.items.len <= max_frames);
        var list: std.ArrayList(Bytes) = .empty;
        if (name.len == 0) return list.items;
        if (std.mem.findScalar(u8, name, '/') != null) {
            const st = sh.stat(a, name) orelse return list.items;
            if (!st.whole and st.meta.mode & 0o111 != 0) try list.append(a, name);
            return list.items;
        }
        const path = sh.scalar("PATH") orelse return list.items;
        var it = std.mem.splitScalar(u8, path, ':');
        for (0..path.len + 1) |_| {
            const entry = it.next() orelse break;
            const dir = if (entry.len == 0) "." else entry;
            const sep: Bytes = if (dir[dir.len - 1] == '/') "" else "/";
            const full = try a.print("{s}{s}{s}", .{ dir, sep, name });
            if (std.mem.eql(u8, dir, "/usr/bin") or std.mem.eql(u8, dir, "/bin")) {
                if (sh.provides(name)) try list.append(a, full);
                continue;
            }
            if (std.mem.eql(u8, full, "/work/bin/bash") and !sh.exists(a, full)) {
                try list.append(a, full);
                continue;
            }
            const st = sh.stat(a, full) orelse continue;
            if (!st.whole and st.meta.mode & 0o111 != 0) try list.append(a, full);
        }
        return list.items;
    }

    /// Whether the shell runs `name` as a utility in `/bin` and `/usr/bin`.
    pub fn provides(sh: *const Shell, name: Bytes) bool {
        assert(name.len > 0);
        assert(sh.hidden.len <= max_len);
        for (sh.hidden) |h| if (std.mem.eql(u8, h, name)) return false;
        return builtins.provided(name);
    }

    pub fn lookPath(sh: *Shell, a: Allocator, name: Bytes) Error!?Found {
        // No file has an empty name.
        if (name.len == 0) return null;
        assert(std.mem.findScalar(u8, name, '/') == null);
        const value = if (sh.default_path) "/bin:/usr/bin" else sh.scalar("PATH");
        // Without PATH, bash's find_user_command_in_path runs a file here by its own name.
        const path = value orelse return if (sh.exists(a, name) and !sh.isDir(a, name))
            .{ .path = name, .script = true, .dot = true }
        else
            null;
        var dot = false;
        // bash's FS_EXEC_PREFERRED: the first executable file, or else the first file.
        var fallback: ?Found = null;
        var it = std.mem.splitScalar(u8, path, ':');
        for (0..path.len + 1) |_| {
            const entry = it.next() orelse break;
            const dir = if (entry.len == 0) "." else entry;
            if (!dot and dir[0] == '.') dot = sh.sameDir(dir);
            const system = std.mem.eql(u8, dir, "/usr/bin") or std.mem.eql(u8, dir, "/bin");
            const sep: Bytes = if (dir[dir.len - 1] == '/') "" else "/";
            const full = try a.print("{s}{s}{s}", .{ dir, sep, name });
            if (system) {
                if (sh.provides(name)) return .{ .path = full, .script = false, .dot = dot };
                continue;
            }
            // `$BASH` names the shell itself, which PATH finds where bash ran for the goldens.
            const itself = std.mem.eql(u8, full, "/work/bin/bash");
            const shell: Found = .{ .path = full, .script = false, .dot = dot };
            if (itself and !sh.exists(a, full)) return shell;
            const st = sh.stat(a, full) orelse continue;
            if (st.whole) continue;
            const found: Found = .{ .path = full, .script = true, .dot = dot };
            if (st.meta.mode & 0o111 != 0) return found;
            if (fallback == null) fallback = found;
        }
        if (fallback) |f| return f;
        return null;
    }

    /// The line a command reports. An interactive shell counts the lines of a function from
    /// its definition, outside any sourced file, as bash's ADJUST_LINE_NUMBER does.
    fn commandLine(sh: *Shell, line: u32) u32 {
        assert(sh.frames.items.len <= max_frames);
        assert(line <= std.math.maxInt(u32));
        if (!sh.env.options.interactive) return line;
        var name: ?Bytes = null;
        var k = sh.frames.items.len;
        while (k > 0) {
            k -= 1;
            switch (sh.frames.items[k].kind) {
                .program => |p| if (p.kind == .source) return line,
                .call => |c| if (name == null and !c.hidden) {
                    name = c.name;
                },
                else => {},
            }
        }
        const f = sh.env.functions.get(name orelse return line) orelse return line;
        return @max(1, line -| f.body.line +| 1);
    }

    /// Whether the code runs in a shell process itself, outside any subshell it forked.
    pub fn topLevel(sh: *Shell) bool {
        var k = sh.frames.items.len;
        assert(k <= std.math.maxInt(u32));
        while (k > 0) {
            k -= 1;
            switch (sh.frames.items[k].kind) {
                .subshell => |s| return s.fresh,
                .capture => return false,
                else => {},
            }
        }
        assert(k == 0);
        return true;
    }

    /// Whether a function runs, so `local` and `declare` create locals.
    pub fn inFunction(sh: *Shell) bool {
        assert(sh.frames.items.len <= std.math.maxInt(u32));
        var k = sh.frames.items.len;
        while (k > 0) {
            k -= 1;
            const f = sh.frames.items[k];
            if (f.kind == .call and !f.kind.call.hidden) return true;
        }
        assert(k == 0);
        return false;
    }

    /// Whether a name is SHELLOPTS or BASHOPTS, which bash computes from the options and
    /// keeps readonly.
    pub fn optionsVar(name: Bytes) bool {
        assert(name.len <= std.math.maxInt(u32));
        return std.mem.eql(u8, name, "SHELLOPTS") or std.mem.eql(u8, name, "BASHOPTS");
    }

    /// The current value of SHELLOPTS or BASHOPTS, or null for any other name.
    fn optionsValue(sh: *Shell, a: Allocator, name: Bytes) Error!?Bytes {
        assert(sh.frames.items.len <= max_frames);
        assert(name.len > 0);
        if (std.mem.eql(u8, name, "SHELLOPTS")) return try builtins.shellopts(sh, a);
        if (std.mem.eql(u8, name, "BASHOPTS")) return try builtins.bashopts(sh, a);
        return null;
    }

    /// Turns on each option an inherited SHELLOPTS or BASHOPTS names, as bash's
    /// initialize_shell_options and initialize_bashopts read them from the environment.
    fn inheritOptions(sh: *Shell) void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        for ([_]Bytes{ "SHELLOPTS", "BASHOPTS" }, 0..) |name, k| {
            const v = sh.env.vars.get(name) orelse continue;
            if (v.value != .scalar or !v.attrs.exported) continue;
            var it = std.mem.tokenizeScalar(u8, v.value.scalar, ':');
            while (it.next()) |option| {
                if (k == 0) _ = sh.setOption(option, true) else builtins.shoptSet(sh, option, true);
            }
        }
    }

    /// Exported variables, as a utility or the host receives its environment.
    pub fn exported(sh: *Shell, a: Allocator) Error![]const utils.Entry {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        var list: std.ArrayList(utils.Entry) = .empty;
        var it = sh.env.vars.map.iterator();
        while (it.next()) |e| {
            const v = e.value_ptr;
            const computed = optionsVar(e.key_ptr.*);
            if (!v.attrs.exported or v.value != .scalar) continue;
            if (v.attrs.unset and !computed) continue;
            const value = try sh.optionsValue(a, e.key_ptr.*) orelse v.value.scalar;
            try list.append(a, .{ .name = e.key_ptr.*, .value = value });
        }
        return list.items;
    }

    /// The exported variables and `_` naming the program a utility runs as, which the call
    /// consumes.
    pub fn programEnv(sh: *Shell, a: Allocator) Error![]const utils.Entry {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.program.len <= max_len);
        defer sh.program = "";
        const list = try sh.exported(a);
        if (sh.program.len == 0) return list;
        var out: std.ArrayList(utils.Entry) = .empty;
        for (list) |e| if (!std.mem.eql(u8, e.name, "_")) try out.append(a, e);
        try out.append(a, .{ .name = "_", .value = sh.program });
        return out.items;
    }

    fn callHost(sh: *Shell, index: u32, argv: []const Bytes) Error!bool {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.parking == null);
        const mark: u32 = @intCast(sh.temp.end_index);
        const status = try sh.askHost(argv) orelse return false;
        if (sh.host.?.stopped) |stop| if (stop.*) return true;
        if (sh.park(index, mark)) return true;
        sh.finish(status);
        assert(sh.frames.items.len <= index);
        return true;
    }

    /// Asks a waiting host again, which phase 5 calls until the answer is there.
    fn askAgain(sh: *Shell, argv: []const Bytes) Error!u8 {
        assert(sh.unpark(askAgain) != null);
        // The host took the command, so it never reports it missing.
        return (try sh.askHost(argv)).?;
    }

    /// The status of the command the host ran, or null when the host lacks it. A host that
    /// waits parks the frame, and the status then means nothing.
    fn askHost(sh: *Shell, argv: []const Bytes) Error!?u8 {
        assert(argv.len > 0);
        const host = sh.host orelse return null;
        const a = sh.alloc();
        var out: std.Io.Writer.Allocating = .init(a);
        var err: std.Io.Writer.Allocating = .init(a);
        const pos: u32 = if (sh.input()) |i| i.pos else 0;
        var unread = false;
        const call: HostCall = .{
            .argv = argv,
            .cwd = sh.env.cwd,
            .stdin = sh.takeInput(),
            .env = try sh.exported(a),
            .fuel = sh.fuel,
            .gpa = sh.gpa,
            .memory = sh.memory / 2,
            .unread = &unread,
            .waits = host.waiting != null,
        };
        const status = host.command(host.context, call, &out.writer, &err.writer);
        const waits = if (host.waiting) |waiting| waiting.* else false;
        if (sh.input()) |i| if (i.feed or unread or waits or status == null) {
            i.pos = pos;
        };
        if (status == null) return null;
        if (host.stopped) |stop| if (stop.*) return status;
        if (waits) {
            sh.parking = .{ .tool = askAgain, .argv = argv };
            sh.proc.?.state = .host;
            return status;
        }
        // A host program's stderr is unbuffered and its stdout leaves at exit, as a
        // program's stdio does when stdout is no terminal.
        try sh.write(2, err.written());
        try sh.write(1, out.written());
        return status;
    }

    fn utility(sh: *Shell, index: u32, argv: []const Bytes) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const a = sh.alloc();
        const name = argv[0];
        var args = argv[1..];
        // BSD base64's `-o FILE` writes where `> FILE` would, and GNU's has no -o.
        if (std.mem.eql(u8, name, "base64")) if (try outputOperand(a, args)) |o| {
            sh.openPath(index, 1, .write, o.path) catch |e| {
                if (e != error.Redirect) return e;
                return sh.finish(1);
            };
            args = o.rest;
        };
        var entries: std.ArrayList(utils.Entry) = .empty;
        // A utility may not read the input a shell reads its program from, so it leaves it.
        const in = sh.input();
        const pos: u32 = if (in) |i| i.pos else 0;
        // A redirection's input dies with the command's frame, which `finish` pops before
        // this runs, so the check reads `feed` while the frame lives.
        const feed = if (in) |i| i.feed else false;
        defer if (feed) {
            in.?.pos = pos;
        };
        if (std.mem.eql(u8, name, "cat")) {
            for (args) |arg| {
                if (std.mem.eql(u8, arg, "-") or (arg.len > 1 and arg[0] == '-')) continue;
                const data = sh.readPath(a, arg) catch continue;
                try entries.append(a, .{ .name = arg, .value = data });
                assert(entries.items.len > 0);
            }
        } else if (utils.inputFiles(name, args)) |k| {
            return sh.finish(try sh.utilityFiles(name, args[0..k], args[k..]));
        }
        const status = try sh.runUtility(name, args, sh.takeInput(), null, entries.items);
        sh.finish(status);
    }

    const Output = struct { path: Bytes, rest: []const Bytes };

    /// Splits BSD's `-o FILE` from a utility's arguments, before any `--`.
    fn outputOperand(a: Allocator, args: []const Bytes) Error!?Output {
        assert(args.len <= max_len);
        var i: u32 = 0;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--")) return null;
            if (!std.mem.eql(u8, args[i], "-o") or i + 1 >= args.len) continue;
            var rest: std.ArrayList(Bytes) = .empty;
            try rest.appendSlice(a, args[0..i]);
            try rest.appendSlice(a, args[i + 2 ..]);
            assert(rest.items.len + 2 == args.len);
            return .{ .path = args[i + 1], .rest = rest.items };
        }
        return null;
    }

    /// Runs a filter over each file operand in turn, after reporting the files it cannot
    /// read, as GNU's filters do. `od` reads its files as one stream.
    fn utilityFiles(sh: *Shell, name: Bytes, args: []const Bytes, paths: []const Bytes) Error!u8 {
        assert(paths.len > 0);
        assert(name.len > 0);
        const a = sh.alloc();
        const joined = std.mem.eql(u8, name, "od");
        var all: std.ArrayList(u8) = .empty;
        var status: u8 = 0;
        for (paths) |path| {
            const data = sh.readPath(a, path) catch |e| {
                if (std.mem.eql(u8, name, "rev")) {
                    try sh.print(2, "rev: cannot open {s}: {s}\n", .{ path, ioMessage(e) });
                } else if (std.mem.eql(u8, name, "tac")) {
                    const msg = "tac: failed to open '{s}' for reading: {s}\n";
                    try sh.print(2, msg, .{ path, ioMessage(e) });
                } else try sh.print(2, "{s}: {s}: {s}\n", .{ name, path, ioMessage(e) });
                status = 1;
                continue;
            };
            if (joined) {
                try all.appendSlice(a, data);
                continue;
            }
            status = @max(status, try sh.runUtility(name, args, data, path, &.{}));
        }
        if (!joined or all.items.len == 0 and status != 0) return status;
        const label: ?Bytes = if (paths.len == 1) paths[0] else null;
        return @max(status, try sh.runUtility(name, args, all.items, label, &.{}));
    }

    /// Runs one stream utility on `stdin` and writes its output. Returns its status.
    fn runUtility(
        sh: *Shell,
        name: Bytes,
        args: []const Bytes,
        stdin: Bytes,
        input_name: ?Bytes,
        entries: []const utils.Entry,
    ) Error!u8 {
        assert(name.len > 0);
        assert(sh.frames.items.len <= max_frames);
        if (std.mem.eql(u8, name, "expr")) if (try sh.exprMatch(args)) |status| return status;
        const a = sh.alloc();
        const size = stdin.len * 4 + (1 << 20);
        // The utility's buffers come from the command's scratch when it has room, which the
        // next command reuses without a map or a fill. Otherwise they come from the heap for
        // the call, so a job's small scratch runs a utility as the shell's does.
        const out_len = @min(size, 32 << 20);
        const err_len = 64 << 10;
        const scratch_len = @min(size * 2 + (4 << 20), 64 << 20);
        const total = out_len + err_len + scratch_len;
        const local = a.rawAlloc(total, .@"1", @returnAddress());
        const all = if (local) |ptr| ptr[0..total] else try reserve(sh.gpa, total);
        defer if (local == null) unreserve(sh.gpa, all);
        const out_buf = all[0..out_len];
        const err_buf = all[out_len..][0..err_len];
        const scratch = all[out_len + err_len ..];
        const result = utils.runStream(name, .{
            .args = args,
            .stdin = stdin,
            .input_name = input_name,
            .stdout = out_buf,
            .stderr = err_buf,
            .scratch = scratch,
            .files = entries,
            .env = try sh.programEnv(a),
        }) catch |e| {
            sh.report("{s}: {s}", .{ name, switch (e) {
                error.Unsupported => "unsupported arguments",
                error.Denied => "permission denied",
                error.Limit => "output limit reached",
                error.Missing => "command not found",
            } });
            return if (e == error.Missing) 127 else 2;
        };
        try sh.write(1, result.stdout);
        try sh.write(2, result.stderr);
        return sh.checkWrite(name, result.status);
    }

    fn callFunction(sh: *Shell, index: u32, f: Function, argv: []const Bytes) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        // Assignments before the call share the function's scope, unlike those before an
        // `eval` that calls it (bash's push_func_var).
        const merge = index < sh.frames.items.len and
            sh.frames.items[index].kind == .exec and sh.execAt(index).scoped;
        var positional: std.ArrayList([]u8) = .empty;
        errdefer {
            for (positional.items) |p| sh.gpa.free(p);
            positional.deinit(sh.gpa);
        }
        for (argv[1..]) |arg| try positional.append(sh.gpa, try sh.gpa.dupe(u8, arg));
        const saved = sh.env.positional;
        // A function inherits the RETURN trap under `set -T` or `declare -t`, unless a DEBUG
        // trap runs (execute_cmd.c, execute_function).
        const keep_return = (sh.env.options.functrace or f.trace) and !sh.in_debug;
        try sh.push(.{ .call = .{
            .positional = saved,
            .name = argv[0],
            .loops = sh.loops,
            .line = sh.line,
            .file = f.file,
            .err_trap = if (sh.env.options.errtrace) null else sh.env.traps[trap_err],
            .return_trap = if (keep_return) null else sh.env.traps[trap_return],
        } });
        if (!sh.env.options.errtrace) sh.env.traps[trap_err] = null;
        if (!keep_return) sh.env.traps[trap_return] = null;
        // The call's frame frees them from here on, also when its body finds no room.
        sh.env.positional = positional;
        positional = .empty;
        if (merge) sh.env.vars.mergeTemp();
        sh.env.vars.enter();
        sh.loops = 0;
        try sh.push(.{ .exec = .{ .cmd = f.body } });
        // bash runs the DEBUG trap as a function starts, before the body's first command.
        if (!sh.in_debug) _ = try sh.runDebug();
    }

    /// Appends the bodies of a function's here-documents to its source, since the parser reads
    /// them after the definition's line and a reparse of the source alone finds none.
    fn withDocs(sh: *Shell, body: *const syntax.Command, source: Bytes) Error!Bytes {
        assert(source.len <= max_len);
        assert(body.redirects.len <= max_len);
        var docs: u32 = 0;
        for (body.redirects) |r| docs += @intFromBool(r.heredoc != null);
        if (docs == 0) return source;
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(sh.alloc(), source);
        for (body.redirects) |r| {
            const doc = r.heredoc orelse continue;
            try out.append(sh.alloc(), '\n');
            try out.appendSlice(sh.alloc(), doc.body);
            try out.appendSlice(sh.alloc(), doc.delimiter);
        }
        assert(out.items.len > source.len);
        return out.items;
    }

    /// Defines a function from its source text, parsed again into permanent storage.
    pub fn define(sh: *Shell, name: Bytes, source: Bytes) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        if (sh.env.functions.get(name)) |old| if (std.mem.eql(u8, old.source, source)) return;
        const a = sh.ast.allocator();
        const text = try a.dupe(u8, source);
        assert(text.len == source.len);
        var parser = syntax.Parser.init(a, text);
        parser.extglob = sh.env.options.extglob;
        parser.lex.line = sh.line;
        const cmds = (parser.next() catch return error.Syntax) orelse return error.Syntax;
        if (cmds.len == 0) return error.Syntax;
        const body = &cmds[0];
        if (body.kind == .simple) return error.Syntax;
        const entry = try sh.env.functions.getOrPut(sh.gpa, name);
        if (!entry.found_existing) entry.key_ptr.* = try sh.gpa.dupe(u8, name);
        const file = try a.dupe(u8, sh.currentFile());
        const old: Function = if (entry.found_existing) entry.value_ptr.* else .{
            .body = body,
            .source = text,
        };
        entry.value_ptr.* = .{
            .body = body,
            .source = text,
            .file = file,
            .exported = old.exported,
            .trace = old.trace,
        };
    }

    fn traceLevel(sh: *Shell) u32 {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        var n: u32 = 1;
        for (sh.frames.items) |f| if (f.kind == .capture) {
            n += 1;
        };
        return n;
    }

    /// Writes an `xtrace` line: PS4, then each word quoted as bash quotes it.
    pub fn trace(sh: *Shell, argv: []const Bytes) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const a = sh.alloc();
        var o: std.ArrayList(u8) = .empty;
        const ps4 = sh.scalar("PS4") orelse "+ ";
        const level = sh.traceLevel();
        if (ps4.len > 0) for (1..level) |_| try o.append(a, ps4[0]);
        try o.appendSlice(a, ps4);
        for (argv, 0..) |w, i| {
            if (i > 0) try o.append(a, ' ');
            try o.appendSlice(a, try traceWord(a, w));
        }
        try o.append(a, '\n');
        try sh.write(sh.traceFd(), o.items);
    }

    /// The descriptor `xtrace` writes to: `BASH_XTRACEFD` when it names an open one, else 2.
    fn traceFd(sh: *Shell) u32 {
        assert(sh.frames.items.len <= max_frames);
        const text = sh.scalar("BASH_XTRACEFD") orelse return 2;
        const fd = std.fmt.parseInt(u32, text, 10) catch return 2;
        if (fd >= max_fd) return 2;
        assert(fd < max_fd);
        if (sh.env.fds[fd] == null) return 2;
        return fd;
    }

    fn traceAssign(sh: *Shell, subs: []const Sub, raw: Bytes) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const eq = assignEq(raw).?;
        const value_raw = raw[eq + 1 ..];
        if (value_raw.len > 0 and value_raw[0] == '(') return sh.trace(&.{raw});
        const value = try expand.string(sh, sh.alloc(), subs, value_raw, .{ .assign = true });
        const text = try std.mem.concat(
            sh.alloc(),
            u8,
            &.{ raw[0 .. eq + 1], try traceWord(sh.alloc(), value) },
        );
        try sh.traceRaw(text);
    }

    fn traceRaw(sh: *Shell, text: Bytes) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const ps4 = sh.scalar("PS4") orelse "+ ";
        try sh.print(sh.traceFd(), "{s}{s}\n", .{ ps4, text });
    }
    /// Sets a `set` option by its long name. Returns false for an unknown name.
    pub fn setOption(sh: *Shell, name: Bytes, on: bool) bool {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const o = &sh.env.options;
        inline for (.{
            "errexit",     "nounset",   "xtrace",   "pipefail",   "noglob",
            "noclobber",   "allexport", "verbose",  "noexec",     "posix",
            "braceexpand", "hashall",   "errtrace", "functrace",  "keyword",
            "onecmd",      "physical",  "notify",   "privileged", "monitor",
            "histexpand",  "history",
        }) |field| {
            if (std.mem.eql(u8, name, field)) {
                @field(o, field) = on;
                return true;
            }
        }
        const vi = std.mem.eql(u8, name, "vi");
        if (vi or std.mem.eql(u8, name, "emacs")) {
            o.vi = vi and on;
            o.emacs = !vi and on;
            return true;
        }
        if (std.mem.eql(u8, name, "ignoreeof") or
            std.mem.eql(u8, name, "interactive-comments") or
            std.mem.eql(u8, name, "nolog")) return true;
        return false;
    }

    /// Turns restricted mode on, as bash's maybe_make_restricted does: PATH, SHELL, ENV,
    /// BASH_ENV and HISTFILE become read-only. A restricted shell cannot turn it off.
    fn restrict(sh: *Shell, on: bool) bool {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        if (!on) return !sh.env.options.restricted;
        for ([_]Bytes{ "PATH", "SHELL", "ENV", "BASH_ENV", "HISTFILE" }) |name| {
            const v = sh.env.vars.ensure(name) catch return false;
            v.attrs.readonly = true;
        }
        sh.env.options.restricted = true;
        return true;
    }

    /// Sets the option a `set` flag letter names. Returns false for an unknown letter.
    pub fn setFlag(sh: *Shell, c: u8, on: bool) bool {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const name: Bytes = switch (c) {
            'e' => "errexit",
            'u' => "nounset",
            'x' => "xtrace",
            'f' => "noglob",
            'C' => "noclobber",
            'a' => "allexport",
            'v' => "verbose",
            'n' => "noexec",
            'B' => "braceexpand",
            'h' => "hashall",
            'E' => "errtrace",
            'T' => "functrace",
            'k' => "keyword",
            't' => "onecmd",
            'P' => "physical",
            'b' => "notify",
            'p' => "privileged",
            'm' => "monitor",
            'H' => "histexpand",
            'r' => return sh.restrict(on),
            'i' => return true,
            else => return false,
        };
        return sh.setOption(name, on);
    }

    pub const Launch = struct {
        src: Bytes,
        name: Bytes,
        rest: []const Bytes,
        options: Options,
        mode_c: bool,
        script: bool = false,
        /// The startup file an interactive shell reads, or null for none.
        rc: ?Bytes = null,
        /// The standard input the program comes from, which its commands read on.
        feed: ?*In = null,
        /// The status of a script that cannot run, which runs nothing.
        fail: ?u8 = null,
    };

    /// Reports an invalid invocation option and bash's usage text. Returns no launch.
    fn badOption(sh: *Shell, arg: Bytes) Error!?Launch {
        assert(sh.frames.items.len <= max_frames);
        assert(arg.len > 0);
        const text = try sh.alloc().print("{s}: {s}: invalid option\n", .{ sh.env.arg0, arg });
        try sh.write(2, text);
        try sh.write(2, try sh.alloc().print(usage_text, .{ sh.env.arg0, sh.env.arg0 }));
        return null;
    }

    /// Reads a shell's arguments as `bash ARGS` takes them. Returns null after an error.
    /// What `launch` reads before the operands: the command of `-c` and whether `-s` came.
    const Flags = struct {
        command: ?Bytes = null,
        from_stdin: bool = false,
        norc: bool = false,
        rcfile: ?Bytes = null,
        help: bool = false,
        version: bool = false,
        /// `-D`: list the `$"..."` strings and run nothing.
        dump: bool = false,
    };

    pub fn launch(sh: *Shell, args: []const Bytes) Error!?Launch {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const saved = sh.env.options;
        defer sh.env.options = saved;
        sh.env.options = .{};
        var i: u32 = 0;
        var f: Flags = .{};
        var leading = true;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--") or std.mem.eql(u8, arg, "-")) {
                i += 1;
                break;
            }
            // Leading long options run `--version` and `--help` before any other option,
            // and the shell then ends (shell.c, parse_long_options).
            const long = if (arg.len < 2 or arg[0] != '-') "" else if (arg[1] == '-')
                arg[2..]
            else
                arg[1..];
            const asks = std.mem.eql(u8, long, "version") or std.mem.eql(u8, long, "help");
            if (leading and asks) {
                if (long[0] == 'h') f.help = true else f.version = true;
                continue;
            }
            const is_long = std.mem.startsWith(u8, arg, "--");
            if (leading and !is_long and (f.help or f.version)) return sh.usageLaunch(args, f);
            leading = leading and is_long;
            const pair = std.mem.eql(u8, arg, "-O") or std.mem.eql(u8, arg, "+O");
            const set_pair = std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "+o");
            // Without a name, -o and -O list the options, as shell.c's parse_shell_options.
            if ((pair or set_pair) and i + 1 >= args.len) {
                try builtins.listInvocation(sh, pair, arg[0] == '+');
                continue;
            }
            if (pair and i + 1 < args.len) {
                if (!builtins.shoptKnown(args[i + 1])) {
                    sh.report("{s}: invalid shell option name", .{args[i + 1]});
                    return null;
                }
                builtins.shoptSet(sh, args[i + 1], arg[0] == '-');
                i += 1;
                continue;
            }
            if (std.mem.startsWith(u8, arg, "--")) {
                if (!try sh.longOption(args, &i, &f)) return null;
                continue;
            }
            if (arg.len < 2 or (arg[0] != '-' and arg[0] != '+')) break;
            if (!try sh.shortOptions(args, &i, &f)) return null;
        }
        if (f.help or f.version) return sh.usageLaunch(args, f);
        if (f.command != null) {
            if (i >= args.len) {
                sh.report("-c: option requires an argument", .{});
                return null;
            }
            f.command = args[i];
            i += 1;
        }
        const l = try sh.launchRest(args, i, f);
        if (f.dump) if (l) |x| try sh.dumpStrings(x.src);
        return l;
    }

    /// Writes each `$"..."` string of a program with its quotes, as `bash -D` lists the
    /// strings to translate.
    fn dumpStrings(sh: *Shell, src: Bytes) Error!void {
        assert(src.len <= max_len);
        assert(sh.env.options.noexec);
        var i: u32 = 0;
        while (i < src.len) : (i += 1) {
            const c = src[i];
            if (c == '\\') {
                i += 1;
            } else if (c == '\'') {
                i = @intCast(std.mem.findScalarPos(u8, src, i + 1, '\'') orelse src.len);
            } else if (c == '$' and i + 1 < src.len and src[i + 1] == '"') {
                const end = syntax.skipOne(src, i + 1, false) catch return;
                try sh.print(1, "{s}\n", .{src[i + 1 .. end]});
                i = end - 1;
            }
        }
    }

    /// Writes what `bash --version` or `bash --help` prints, and returns a launch that
    /// runs nothing, as the shell then ends with status 0.
    fn usageLaunch(sh: *Shell, args: []const Bytes, f: Flags) Error!?Launch {
        assert(sh.frames.items.len <= max_frames);
        assert(f.help or f.version);
        const name = sh.env.arg0;
        if (f.version) {
            try sh.write(1, version_text);
        } else {
            try sh.print(1, "GNU bash, version 5.3.9(1)-release-(" ++ machine ++ ")\n", .{});
            try sh.print(1, usage_text, .{ name, name });
            try sh.print(1, help_tail, .{ name, name });
        }
        return sh.launchRest(args, @intCast(args.len), .{ .command = "" });
    }

    /// Reads one cluster of short invocation options, such as `-ec`. Returns false after
    /// an error.
    fn shortOptions(sh: *Shell, args: []const Bytes, i: *u32, f: *Flags) Error!bool {
        const arg = args[i.*];
        assert(arg.len >= 2);
        for (arg[1..]) |c| switch (c) {
            'c' => f.command = "",
            's' => f.from_stdin = true,
            'i' => sh.env.options.interactive = true,
            'r' => sh.env.options.restricted = arg[0] == '-',
            'l' => builtins.shoptSet(sh, "login_shell", arg[0] == '-'),
            'D' => {
                f.dump = true;
                sh.env.options.noexec = true;
            },
            'o' => {
                i.* += 1;
                const option = if (i.* < args.len) args[i.*] else "";
                if (!sh.setOption(option, arg[0] == '-')) {
                    sh.report("{s}: {s}: invalid option name", .{ sh.env.arg0, option });
                    return false;
                }
            },
            else => if (!sh.setFlag(c, arg[0] == '-')) {
                _ = try sh.badOption(try sh.alloc().print("{c}{c}", .{ arg[0], c }));
                return false;
            },
        };
        assert(i.* <= args.len);
        return true;
    }

    /// Reads one long invocation option. Returns false after an error.
    fn longOption(sh: *Shell, args: []const Bytes, i: *u32, f: *Flags) Error!bool {
        assert(sh.frames.items.len <= max_frames);
        const arg = args[i.*];
        assert(std.mem.startsWith(u8, arg, "--"));
        const long = arg[2..];
        assert(long.len <= arg.len);
        if (!long_options.has(long)) {
            _ = try sh.badOption(arg);
            return false;
        }
        if (std.mem.eql(u8, long, "posix")) sh.env.options.posix = true;
        if (std.mem.eql(u8, long, "norc")) f.norc = true;
        if (std.mem.eql(u8, long, "login")) builtins.shoptSet(sh, "login_shell", true);
        const takes = std.mem.eql(u8, long, "rcfile") or std.mem.eql(u8, long, "init-file");
        if (takes and i.* + 1 >= args.len) {
            const text = try sh.alloc().print(
                "{s}: {s}: option requires an argument\n",
                .{ sh.env.arg0, long },
            );
            try sh.write(2, text);
            return false;
        }
        if (takes) {
            i.* += 1;
            f.rcfile = args[i.*];
        }
        return true;
    }

    /// Builds a launch from the operands after the options: a command, standard input, or
    /// a script file.
    fn launchRest(sh: *Shell, args: []const Bytes, i: u32, f: Flags) Error!?Launch {
        assert(sh.frames.items.len <= max_frames);
        assert(i <= args.len);
        if (sh.env.options.monitor or sh.env.options.interactive) {
            // A shell without a terminal starts without job control, as bash reports.
            sh.env.options.monitor = false;
            const text = try sh.alloc().print(
                "{s}: cannot set terminal process group (-1): Inappropriate ioctl for device\n" ++
                    "{s}: no job control in this shell\n",
                .{ sh.env.arg0, sh.env.arg0 },
            );
            try sh.write(2, text);
        }
        var out: Launch = .{
            .src = "",
            .name = sh.env.arg0,
            .rest = &.{},
            .options = sh.env.options,
            .mode_c = f.command != null,
        };
        if (out.options.interactive and !f.norc) {
            out.rc = f.rcfile orelse if (sh.scalar("HOME")) |home|
                try sh.alloc().print("{s}/.bashrc", .{home})
            else
                null;
        }
        if (f.command) |c| {
            out.src = c;
            if (i < args.len) out.name = args[i];
            out.rest = args[@min(i + 1, args.len)..];
            return out;
        }
        if (f.from_stdin or i >= args.len) {
            out.rest = args[i..];
            const in = sh.input() orelse return out;
            out.src = in.data[@min(in.pos, in.data.len)..];
            out.feed = in;
            return out;
        }
        out.name = args[i];
        out.rest = args[i + 1 ..];
        out.script = true;
        if (sh.isDir(sh.alloc(), args[i])) return sh.badScript(out, "Is a directory");
        out.src = sh.readPath(sh.alloc(), args[i]) catch |e| {
            const text = try sh.alloc().print(
                "{s}: {s}: {s}\n",
                .{ sh.env.arg0, args[i], ioMessage(e) },
            );
            try sh.write(2, text);
            // bash ends with 127, or with 1 under -e, when it cannot open the script.
            out.fail = if (out.options.errexit) 1 else 127;
            return out;
        };
        // bash's check_binary_file refuses a NUL in the first line of its first 80 bytes.
        const head = out.src[0..@min(out.src.len, 80)];
        const line = head[0 .. std.mem.findScalar(u8, head, '\n') orelse head.len];
        if (std.mem.findScalar(u8, line, 0) != null) {
            return sh.badScript(out, "cannot execute binary file");
        }
        return out;
    }

    /// Starts an interactive shell's main program: it echoes each line it reads after a
    /// prompt, records history, and reads its startup file first.
    fn startInteractive(sh: *Shell, l: Launch) Error!void {
        assert(sh.frames.items.len <= max_frames);
        if (!l.options.interactive) {
            // A non-interactive bash drops the prompts it imported (shell.c, main).
            sh.env.vars.remove("PS1");
            sh.env.vars.remove("PS2");
            return;
        }
        const top = sh.topFrame();
        assert(top.kind == .program);
        top.kind.program.prompts = !l.mode_c and !l.script;
        sh.env.options.history = true;
        sh.env.options.histexpand = true;
        sh.env.options.expand_aliases = true;
        top.kind.program.load_history = true;
        if (sh.env.vars.get("PS1") == null) try sh.setVar("PS1", .{ .value = "\\s-\\v\\$ " });
        // An interactive bash edits in emacs mode and keeps its history in HISTFILE, which
        // bash_default_histfile names.
        if (!sh.env.options.vi) sh.env.options.emacs = true;
        if (sh.env.vars.get("HISTFILE") == null) {
            const file: Bytes = if (sh.env.options.posix) ".sh_history" else ".bash_history";
            const home = sh.scalar("HOME") orelse "";
            const path = try sh.alloc().print("{s}/{s}", .{ home, file });
            try sh.setVar("HISTFILE", .{ .value = path });
        }
        const rc = l.rc orelse return;
        const text = sh.readPath(sh.gpa, rc) catch return;
        defer sh.gpa.free(text);
        const copy = try sh.alloc().dupe(u8, text);
        try sh.pushProgram(copy, .source);
        sh.topFrame().kind.program.file = rc;
    }

    /// Runs `bash ARGS` as a new shell process on a copy of the state, with only exported
    /// variables.
    /// The shell's `$0` is the name it ran as, or the name `exec -a` gave.
    fn nestedShell(sh: *Shell, invoked: Bytes, args: []const Bytes) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        var l = try sh.launch(args) orelse return sh.finish(
            if (args.len > 0 and args[0][0] == '-') 2 else 127,
        );
        if (l.fail) |n| return sh.finish(n);
        const top = sh.topFrame();
        // Outside job control only `sh -c` runs apart, whose text the job runs as given.
        const apart = (sh.env.options.monitor or (l.mode_c and isShell(invoked))) and
            !sh.replaces(top);
        if (top.kind == .exec and apart) {
            const argv = try sh.alloc().alloc(Bytes, args.len + 1);
            argv[0] = invoked;
            @memcpy(argv[1..], args);
            if (try jobs.runForeground(sh, top.kind.exec.cmd, argv)) return sh.finish(0);
        }
        if (l.name.ptr == sh.env.arg0.ptr) l.name = sh.exec_name orelse invoked;
        const saved = try sh.enterSubshell();
        const level = sh.subshell;
        sh.push(.{ .subshell = .{ .saved = saved, .fresh = true, .level = level } }) catch |e| {
            sh.restore(saved);
            return e;
        };
        sh.subshell = 0;
        if (saved.exec) {
            // A job of one command runs the nested shell in its own process.
            sh.env.pid = saved.pid;
            sh.env.ppid = saved.ppid;
        }
        try sh.freshEnv(l.name, l.rest, l.options, l.mode_c);
        // A new shell process starts with $? at 0, so an empty program exits 0.
        sh.status = 0;
        sh.env.script = l.script;
        try sh.pushProgram(l.src, .main);
        sh.feedProgram(l);
        try sh.startInteractive(l);
    }

    /// Reports a script bash refuses to run, under the script's own name, with status 126.
    fn badScript(sh: *Shell, l: Launch, why: Bytes) Error!?Launch {
        assert(l.script);
        assert(why.len > 0);
        try sh.print(2, "{s}: {s}: {s}\n", .{ l.name, l.name, why });
        var out = l;
        out.fail = 126;
        return out;
    }

    /// Lets the commands of a program read from standard input share it with the parser,
    /// as bash reads its input a line at a time.
    fn feedProgram(sh: *Shell, l: Launch) void {
        assert(sh.frames.items.len <= max_frames);
        const in = l.feed orelse return;
        const top = sh.topFrame();
        assert(top.kind == .program);
        top.kind.program.feed = in;
        in.feed = true;
        top.kind.program.feed_base = @intCast(@min(in.pos, in.data.len));
    }

    /// Replaces the subshell's state with what a new shell process starts with.
    fn freshEnv(
        sh: *Shell,
        name: Bytes,
        args: []const Bytes,
        options: Options,
        mode_c: bool,
    ) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const gpa = sh.gpa;
        var store: vars.Store = .{ .gpa = gpa };
        var it = sh.env.vars.map.iterator();
        while (it.next()) |e| {
            const at = e.value_ptr.attrs;
            const computed = optionsVar(e.key_ptr.*);
            if (!at.exported or e.value_ptr.value != .scalar or (at.unset and !computed)) continue;
            const v = try store.ensure(e.key_ptr.*);
            const value = try sh.optionsValue(sh.alloc(), e.key_ptr.*);
            try store.setScalar(v, value orelse e.value_ptr.value.scalar);
            v.attrs.exported = true;
        }
        // The environment holds `_` as the path the shell ran by, which the shell imports.
        if (sh.program.len > 0) {
            const v = try store.ensure("_");
            try store.setScalar(v, sh.program);
            v.attrs.exported = true;
            sh.program = "";
        }
        const cwd = try gpa.dupe(u8, sh.env.cwd);
        assert(cwd.len == sh.env.cwd.len);
        // A new shell imports each exported function, as bash reads BASH_FUNC_NAME%%.
        var functions: std.StringHashMapUnmanaged(Function) = .empty;
        var fit = sh.env.functions.iterator();
        while (fit.next()) |e| if (e.value_ptr.exported) {
            try functions.put(gpa, try gpa.dupe(u8, e.key_ptr.*), e.value_ptr.*);
        };
        const fds = sh.env.fds;
        const pid = sh.env.pid;
        const ppid = sh.env.ppid;
        var ignored = sh.env.ignored;
        if (sh.env.tty_ignored) ignored |= (1 << 20) | (1 << 21) | (1 << 22);
        const pgid = sh.env.pgid;
        const limits = sh.env.limits;
        for (sh.env.traps, 0..) |t, n| {
            if (n == 0 or n >= 64) continue;
            const bit = @as(u64, 1) << @intCast(n);
            // A new program keeps an ignored signal and resets a caught one to its default.
            const empty = t != null and t.?.len == 0;
            if (empty or (t == null and sh.env.async_ignored & bit != 0)) ignored |= bit;
        }
        sh.env.deinit(gpa);
        sh.env = .{
            .vars = store,
            .functions = functions,
            .cwd = cwd,
            .fds = fds,
            .options = options,
            .arg0 = try gpa.dupe(u8, name),
            .mode_c = mode_c,
            .pid = pid,
            .ppid = ppid,
            .top = pid,
            .owner = pid,
            .ignored = ignored,
            .pgid = pgid,
            .limits = limits,
        };
        for (args) |arg| try sh.env.positional.append(gpa, try gpa.dupe(u8, arg));
        try sh.defaults();
    }

    /// Takes the physical working directory unless an inherited PWD names the same one, as
    /// bash's set_working_directory checks at startup.
    fn physicalStart(sh: *Shell) Error!void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.env.cwd.len > 0);
        const real = switch (try metadata.canonical(sh, sh.env.cwd, .all, true)) {
            .path => |p| try sh.logical(p),
            .err => return,
        };
        if (sh.scalar("PWD")) |inherited| if (inherited.len > 0 and inherited[0] == '/') {
            const same = switch (try metadata.canonical(sh, inherited, .all, true)) {
                .path => |p| std.mem.eql(u8, try sh.logical(p), real),
                .err => false,
            };
            if (same) return;
        };
        if (std.mem.eql(u8, real, sh.env.cwd)) return;
        const owned = try sh.gpa.dupe(u8, real);
        sh.gpa.free(sh.env.cwd);
        sh.env.cwd = owned;
        assert(sh.env.cwd.len > 0);
    }

    /// Sets SHLVL one past the environment's, exported, and SECONDS as an integer variable,
    /// so `SECONDS+=N` adds.
    fn countedVars(sh: *Shell) Error!void {
        assert(sh.frames.items.len <= max_frames);
        const old = sh.env.vars.get("SHLVL");
        const text = if (old) |v| (if (v.value == .scalar) v.value.scalar else "0") else "0";
        const level = std.fmt.parseInt(i64, std.mem.trim(u8, text, " "), 10) catch 0;
        const shlvl = try sh.env.vars.ensure("SHLVL");
        try sh.env.vars.setScalar(shlvl, try sh.alloc().print("{d}", .{@max(level, 0) + 1}));
        shlvl.attrs.exported = true;
        if (sh.env.vars.get("SECONDS") == null) {
            const secs = try sh.env.vars.ensure("SECONDS");
            secs.attrs.integer = true;
            secs.attrs.unset = true;
        }
        assert(sh.env.vars.get("SHLVL") != null);
    }

    /// The PATH bash sets when its environment has none.
    const bash_path = "/usr/local/bin:/usr/local/sbin:/usr/bin:/usr/sbin:/bin:/sbin:.";
    /// The BASH_LOADABLES_PATH bash 5.3's config-top.h sets.
    const loadables_path = "/usr/local/lib/bash:/usr/lib/bash:/opt/local/lib/bash:" ++
        "/usr/pkg/lib/bash:/opt/pkg/lib/bash:.";

    /// Sets the variables every shell starts with, unless the environment set them.
    pub fn defaults(sh: *Shell) Error!void {
        assert(sh.frames.items.len <= max_frames);
        const table = [_][2]Bytes{
            .{ "IFS", " \t\n" },                         .{ "PS4", "+ " },
            .{ "OPTIND", "1" },                          .{ "BASH_VERSION", "5.3.9(1)-release" },
            .{ "PS2", "> " },                            .{ "HOSTNAME", "zembed" },
            .{ "SHELL", "/bin/sh" },                     .{ "BASH", "/work/bin/bash" },
            .{ "OPTERR", "1" },                          .{ "PPID", "" },
            .{ "UID", "1000" },                          .{ "EUID", "1000" },
            .{ "COMP_WORDBREAKS", " \t\n\"'@><=;|&(:" }, .{ "MACHTYPE", machine },
            .{ "HOSTTYPE", "aarch64" },                  .{ "OSTYPE", "linux-gnu" },
            .{ "PATH", bash_path },                      .{ "TERM", "dumb" },
            .{ "BASH_LOADABLES_PATH", loadables_path },
        };
        const ppid = try sh.alloc().print("{d}", .{sh.env.ppid});
        for (table) |t| {
            if (sh.env.vars.get(t[0]) != null) continue;
            const v = try sh.env.vars.ensure(t[0]);
            try sh.env.vars.setScalar(v, if (std.mem.eql(u8, t[0], "PPID")) ppid else t[1]);
        }
        // bash's variables.c makes these integers, and the ids readonly too.
        for ([_]Bytes{ "UID", "EUID", "PPID", "OPTIND" }) |name| {
            const v = sh.env.vars.get(name) orelse continue;
            v.attrs.integer = true;
            v.attrs.readonly = !std.mem.eql(u8, name, "OPTIND");
        }
        try sh.countedVars();
        sh.inheritOptions();
        const underscore = try sh.env.vars.ensure("_");
        if (!underscore.attrs.exported) try sh.env.vars.setScalar(underscore, sh.env.arg0);
        try sh.physicalStart();
        const pwd = try sh.env.vars.ensure("PWD");
        try sh.env.vars.setScalar(pwd, sh.env.cwd);
        pwd.attrs.exported = true;
        // bash makes OLDPWD exported but unset at startup unless it names a directory, so the
        // first `cd` exports it (initialize_shell_variables in bash's variables.c).
        const inherited = sh.scalar("OLDPWD");
        if (inherited == null or !sh.isDir(sh.alloc(), inherited.?)) {
            const oldpwd = try sh.env.vars.ensure("OLDPWD");
            try sh.env.vars.setScalar(oldpwd, "");
            oldpwd.attrs.unset = true;
            oldpwd.attrs.exported = true;
        }
        const versinfo = try sh.env.vars.ensure("BASH_VERSINFO");
        if (versinfo.value == .scalar) {
            for ([_]Bytes{ "5", "3", "9", "1", "release", machine }, 0..) |part, k| {
                try sh.env.vars.setIndex(versinfo, @intCast(k), part);
            }
            versinfo.attrs.readonly = true;
        }
        assert(sh.env.vars.get("IFS") != null);
    }
    fn deinit(sh: *Shell) void {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        while (sh.frames.items.len > 0) sh.pop();
        sh.frames.deinit(sh.gpa);
        for (sh.persist.items) |o| sh.freeOpen(o);
        sh.persist.deinit(sh.gpa);
        sh.pipestatus.deinit(sh.gpa);
        if (sh.bind) |b| {
            b.deinit(sh.gpa);
            sh.gpa.destroy(b);
        }
        sh.history.deinit(sh.gpa);
        sh.completion.deinit(sh.gpa);
        sh.env.deinit(sh.gpa);
        sh.ast.deinit();
        sh.arith_cache.deinit();
        sh.freeOut(sh.stdout);
        sh.freeOut(sh.stderr);
        sh.* = undefined;
    }
    pub fn execAtSubs(sh: *Shell, index: u32) []const Sub {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        if (index >= sh.frames.items.len or sh.frames.items[index].kind != .exec) return &.{};
        return sh.frames.items[index].kind.exec.subs.items;
    }
    /// Runs the trap of the signal `kill` sent, or ends the shell as the signal would.
    fn deliverSignal(sh: *Shell) Error!void {
        assert(sh.frames.items.len <= max_frames);
        const sig = sh.signal;
        sh.signal = 0;
        assert(sig < trap_count);
        if (sh.ignores(sig)) return;
        if (sh.env.traps[sig]) |text| {
            if (text.len == 0) return;
            return sh.pushSignalTrap(text);
        }
        if (jobs.stopSelf(sh, sig)) return;
        if (ignoredByDefault(sig) or sh.asyncIgnores(sig)) return;
        // A shell ignores SIGQUIT, and an interactive one SIGTERM too, as bash's
        // initialize_signals sets them. Its subshells take the default action again.
        const top = sh.subshell == 0;
        if (top and sig == 3) return;
        if (top and sh.env.options.interactive and sig == 15) return;
        sh.status = @intCast(128 + sig);
        sh.signal_end = sig;
        sh.unwind = .{ .kind = .exit };
    }

    /// Whether the shell started with `sig` ignored, so no trap catches it.
    pub fn ignores(sh: *const Shell, sig: u32) bool {
        assert(sig < trap_count);
        if (sig == 0 or sig >= 64) return false;
        assert(sig < 64);
        return sh.env.ignored & (@as(u64, 1) << @intCast(sig)) != 0;
    }

    /// Whether an asynchronous list ignores `sig` while no trap catches it.
    pub fn asyncIgnores(sh: *const Shell, sig: u32) bool {
        assert(sig < trap_count);
        if (sig == 0 or sig >= 64) return false;
        assert(sig < 64);
        return sh.env.async_ignored & (@as(u64, 1) << @intCast(sig)) != 0;
    }

    /// Whether a signal without a trap leaves the process running.
    pub fn ignoredByDefault(sig: u32) bool {
        assert(sig < trap_count);
        assert(trap_count > 28);
        return switch (sig) {
            17, 18, 19, 20, 21, 22, 23, 28 => true,
            else => false,
        };
    }
    /// The text of a simple command as `BASH_COMMAND` holds it: its words as written and
    /// its redirections as bash's make_command_string prints them.
    fn commandText(sh: *Shell, cmd: *const Command) Error!Bytes {
        assert(sh.frames.items.len <= max_frames);
        assert(cmd.kind == .simple);
        const words = cmd.kind.simple;
        // A simple command of words on one line prints as its words joined by spaces. The
        // printer formats the commands inside a substitution again, so those take it.
        const plain = !cmd.time and !cmd.negate and cmd.redirects.len == 0 and words.len > 0 and
            for (words) |w| {
                if (std.mem.findAny(u8, w.raw, "\n(`") != null) break false;
            } else true;
        if (!plain) return printer.job(sh.alloc(), (cmd)[0..1]);
        if (words.len == 1) return words[0].raw;
        var out: std.ArrayList(u8) = .empty;
        for (words, 0..) |w, k| {
            if (k > 0) try out.append(sh.alloc(), ' ');
            try out.appendSlice(sh.alloc(), w.raw);
        }
        return out.items;
    }

    /// Sets `BASH_COMMAND` and runs the DEBUG trap before a simple, arithmetic or conditional
    /// command. Returns whether the trap runs.
    fn debugTrap(sh: *Shell, cmd: *const Command) Error!bool {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        if (sh.in_debug) return false;
        if (sh.debug_ran) {
            sh.debug_ran = false;
            return false;
        }
        const a = sh.alloc();
        const text = switch (cmd.kind) {
            .simple => try sh.commandText(cmd),
            .arith => |e| try std.mem.concat(a, u8, &.{ "((", e, "))" }),
            .cond => |tokens| try condText(a, tokens),
            .case => |c| try std.mem.concat(a, u8, &.{ "case ", c.word.raw, " in" }),
            else => return false,
        };
        // A trap's own commands leave BASH_COMMAND naming the command that ran the trap.
        if (sh.trap_depth == 0) {
            const v = sh.env.vars.getHot(.command) orelse
                try sh.env.vars.ensure("BASH_COMMAND");
            try sh.env.vars.setScalar(v, text);
        }
        sh.line = sh.commandLine(cmd.line);
        return sh.runDebug();
    }

    /// Runs the RETURN trap as a function or a sourced file ends, unless one runs already
    /// (trap.c, run_return_trap). Returns whether the trap runs.
    fn runReturn(sh: *Shell) Error!bool {
        assert(sh.frames.items.len <= max_frames);
        assert(sh.timeout_count <= max_timeouts);
        const before = sh.before_return;
        sh.before_return = null;
        const trap = sh.env.traps[trap_return] orelse return false;
        if (sh.in_return or trap.len == 0) return false;
        try sh.pushTrap(trap);
        // The trap runs inside `return`, so it reads the status from before, and the
        // function returns its operand when the trap ends.
        if (before) |status| sh.status = status;
        sh.topFrame().kind.program.ret = true;
        sh.in_return = true;
        return true;
    }

    /// Runs the DEBUG trap, which a function inherits only under `set -T`.
    fn runDebug(sh: *Shell) Error!bool {
        assert(sh.frames.items.len <= max_frames);
        assert(!sh.in_debug);
        const trap = sh.env.traps[trap_debug] orelse return false;
        if (!sh.env.options.functrace) for (sh.frames.items) |f| if (f.kind == .call) return false;
        try sh.pushTrap(trap);
        sh.topFrame().kind.program.debug = true;
        sh.in_debug = true;
        return true;
    }

    /// Under `extdebug`, a DEBUG trap that fails skips its command with status 0, and one
    /// that returns 2 in a function or a sourced file returns from it. bash's
    /// `execute_simple_command` and `run_debug_trap`.
    fn debugVerdict(sh: *Shell) enum { run, skip, ret } {
        assert(sh.frames.items.len > 0);
        assert(sh.unwind == null);
        if (!builtins.shoptGet(sh, "extdebug")) return .run;
        if (sh.debug_status == 0) return .run;
        if (sh.debug_status == 2 and builtins.inFunction(sh)) {
            sh.status = 2;
            sh.unwind = .{ .kind = .ret };
            return .ret;
        }
        return .skip;
    }

    /// Runs the DEBUG trap before a nonempty expression of an arithmetic `for`. Returns
    /// whether the trap runs.
    fn debugArith(sh: *Shell, cmd: *const Command, text: Bytes) Error!bool {
        assert(cmd.kind == .arith_for);
        assert(sh.frames.items.len > 0);
        if (sh.in_debug or sh.env.traps[trap_debug] == null) return false;
        if (std.mem.trim(u8, text, " \t\n").len == 0) return false;
        if (sh.trap_depth == 0) {
            const v = try sh.env.vars.ensure("BASH_COMMAND");
            const shown = try std.mem.concat(sh.alloc(), u8, &.{ "((", text, "))" });
            try sh.env.vars.setScalar(v, shown);
        }
        sh.line = sh.commandLine(cmd.line);
        return sh.runDebug();
    }

    /// Runs the DEBUG trap before an iteration of `for`, with the loop's head in
    /// `BASH_COMMAND`. Returns whether the trap runs.
    fn debugFor(sh: *Shell, cmd: *const Command) Error!bool {
        assert(cmd.kind == .@"for");
        assert(sh.frames.items.len > 0);
        if (sh.in_debug or sh.env.traps[trap_debug] == null) return false;
        const f = cmd.kind.@"for";
        const a = sh.alloc();
        var text: std.ArrayList(u8) = .empty;
        try text.print(a, "for {s}", .{f.name});
        if (f.words) |words| {
            try text.appendSlice(a, " in");
            for (words) |w| try text.print(a, " {s}", .{w.raw});
        }
        const v = try sh.env.vars.ensure("BASH_COMMAND");
        try sh.env.vars.setScalar(v, text.items);
        sh.line = sh.commandLine(cmd.line);
        return sh.runDebug();
    }
};

/// The text of a `[[ ]]` command as `BASH_COMMAND` holds it.
fn condText(a: Allocator, tokens: []const syntax.CondToken) Error!Bytes {
    assert(tokens.len <= max_len);
    var o: std.ArrayList(u8) = .empty;
    try o.appendSlice(a, "[[");
    for (tokens) |t| {
        try o.append(a, ' ');
        try o.appendSlice(a, t.word.raw);
    }
    try o.appendSlice(a, " ]]");
    assert(o.items.len >= 5);
    return o.items;
}

/// Quotes `s` in double quotes, as `declare -p` prints array values.
pub fn dquote(a: Allocator, s: Bytes) Error!Bytes {
    assert(s.len <= max_len);
    for (s) |c| if (c < 0x20 or c == 0x7f) return expand.ansiQuote(a, s);
    // bash's ansic_shouldquote counts a byte outside valid UTF-8 as unprintable.
    if (!std.unicode.utf8ValidateSlice(s)) return expand.ansiQuote(a, s);
    var o: std.ArrayList(u8) = .empty;
    try o.append(a, '"');
    for (s) |c| {
        if (c == '"' or c == '\\' or c == '$' or c == '`') try o.append(a, '\\');
        try o.append(a, c);
    }
    try o.append(a, '"');
    assert(o.items.len >= 2);
    return o.items;
}

fn isLoop(cmd: *const Command) bool {
    return switch (cmd.kind) {
        .loop, .@"for", .arith_for => true,
        else => false,
    };
}

/// Returns line `n` of `src`, counting from zero.
fn lineOf(src: Bytes, n: u32) Bytes {
    assert(src.len <= max_len);
    var it = std.mem.splitScalar(u8, src, '\n');
    var k: u32 = 0;
    while (it.next()) |line| : (k += 1) if (k == n) return line;
    return "";
}

/// Removes the backslashes that quote `$`, `` ` `` and `\` inside backquotes.
/// The command of a backquoted substitution: a backslash before `$`, a backquote or a
/// backslash drops, one before a newline drops with it, and inside double quotes one before
/// `"` drops too.
fn backtick(a: Allocator, body: Bytes, quoted: bool) Error!Bytes {
    assert(body.len <= max_len);
    var o: std.ArrayList(u8) = .empty;
    const escaped: Bytes = if (quoted) "$`\\\"" else "$`\\";
    var i: u32 = 0;
    while (i < body.len) : (i += 1) {
        if (body[i] == '\\' and i + 1 < body.len and body[i + 1] == '\n') {
            i += 1;
            continue;
        }
        if (body[i] == '\\' and i + 1 < body.len and
            std.mem.findScalar(u8, escaped, body[i + 1]) != null)
        {
            i += 1;
        }
        try o.append(a, body[i]);
        assert(o.items.len > 0);
    }
    assert(o.items.len <= body.len);
    return o.items;
}

/// Whether `at` lies inside double quotes of `raw`, read as scanSubs reads a word.
fn quotedAt(raw: Bytes, at: u32) bool {
    assert(at <= raw.len);
    assert(raw.len <= max_len);
    var i: u32 = 0;
    var dq = false;
    while (i < at) {
        const c = raw[i];
        const n: u8 = if (i + 1 < raw.len) raw[i + 1] else 0;
        if (c == '\\') {
            i += 2;
        } else if (c == '\'' and !dq) {
            i = @intCast(if (std.mem.findScalarPos(u8, raw, i + 1, '\'')) |e| e + 1 else raw.len);
        } else if (c == '"') {
            dq = !dq;
            i += 1;
        } else if (c == '`' or (c == '$' and (n == '(' or n == '{'))) {
            const end: u32 = @intCast(syntax.skipOne(raw, i, dq) catch return dq);
            // Inside `${...}` or `$(...)` a backquote reads as outside double quotes.
            if (end > at) return false;
            i = end;
        } else i += 1;
    }
    return dq;
}

/// A substitution's commands as `startCapture` and `startFunsub` run them. `current` marks a
/// `${ cmd; }`, which runs in the shell itself rather than a subshell.
pub const SubText = struct { text: Bytes, current: bool };

/// Appends the commands of each substitution in `raw`, a word or an unquoted here-document
/// body, that the command runs before it expands its words.
pub fn substitutionTexts(
    a: Allocator,
    raw: Bytes,
    heredoc: bool,
    out: *std.ArrayList(SubText),
) Error!void {
    assert(raw.len <= max_len);
    var list: std.ArrayList(Bytes) = .empty;
    try scanSubs(a, raw, &list, heredoc);
    for (list.items) |sub| {
        assert(sub.len >= 2);
        const base = @intFromPtr(raw.ptr);
        const quoted = !heredoc and quotedAt(raw, @intCast(@intFromPtr(sub.ptr) - base));
        const funsub = sub[0] == '$' and sub[1] == '{';
        const text = if (sub[0] == '`')
            try backtick(a, sub[1 .. sub.len - 1], quoted)
        else if (funsub and sub[2] == '|') sub[3 .. sub.len - 1] else sub[2 .. sub.len - 1];
        try out.append(a, .{ .text = text, .current = funsub });
    }
}

/// Appends each command or process substitution in `raw` that expansion will read.
fn scanSubs(a: Allocator, raw: Bytes, list: *std.ArrayList(Bytes), heredoc: bool) Error!void {
    assert(raw.len <= max_len);
    var i: u32 = 0;
    var dq = false;
    while (i < raw.len) {
        const c = raw[i];
        const n: u8 = if (i + 1 < raw.len) raw[i + 1] else 0;
        const third: u8 = if (i + 2 < raw.len) raw[i + 2] else 0;
        if (c == '\\') {
            i += 2;
        } else if (c == '\'' and !dq and !heredoc) {
            i = @intCast(if (std.mem.findScalarPos(u8, raw, i + 1, '\'')) |e| e + 1 else raw.len);
        } else if (c == '"' and !heredoc) {
            dq = !dq;
            i += 1;
        } else if (c == '$' and n == '(' and third == '(' and !arithAt(raw, i, dq or heredoc)) {
            const end = syntax.skipOne(raw, i, dq or heredoc) catch return;
            try list.append(a, raw[i..end]);
            i = end;
        } else if (c == '`' or (c == '$' and n == '(' and third != '(') or
            (c == '$' and n == '{' and syntax.funsub(raw, i)))
        {
            const end = syntax.skipOne(raw, i, dq or heredoc) catch return;
            try list.append(a, raw[i..end]);
            assert(list.items.len > 0);
            i = end;
        } else if ((c == '<' or c == '>') and n == '(' and !dq and !heredoc) {
            const end = syntax.balanced(raw, i + 1) catch return;
            try list.append(a, raw[i..end]);
            i = end;
        } else if (c == '$' and n == '\'' and !dq and !heredoc) {
            i = syntax.skipOne(raw, i, false) catch return;
        } else i += 1;
    }
    assert(i >= raw.len);
}

/// Whether the `$((` at `i` closes with `))` as an arithmetic expansion. One that closes with
/// `) )` is a command substitution of a subshell. A construct that does not close counts as
/// arithmetic, which reports the error.
fn arithAt(raw: Bytes, i: u32, dq: bool) bool {
    assert(i + 2 < raw.len);
    assert(raw[i] == '$');
    const r = syntax.arithEnd(raw, i, dq) catch return true;
    return r.end >= i + 5 and r.arith;
}

/// Returns the index of `=` in `[key]=value` or `[key]+=value`.
fn keyed(raw: Bytes) ?u32 {
    assert(raw.len <= max_len);
    var depth: u32 = 0;
    var i: u32 = 0;
    while (i < raw.len) {
        if (raw[i] == '[') depth += 1;
        if (raw[i] == ']') {
            depth -= 1;
            if (depth == 0) break;
            assert(depth != 0);
            assert(depth != 0);
        }
        i = syntax.skipOne(raw, i, false) catch return null;
    }
    if (i + 1 >= raw.len) return null;
    if (raw[i + 1] == '=') return i + 1;
    if (raw[i + 1] == '+' and i + 2 < raw.len and raw[i + 2] == '=') return i + 2;
    return null;
}

/// Quotes a word for `xtrace` output, as bash's `sh_single_quote` does when needed.
pub fn traceWord(a: Allocator, w: Bytes) Error!Bytes {
    assert(w.len <= max_len);
    if (w.len == 0) return "''";
    assert(w.len != 0);
    var plain = true;
    for (w) |c| {
        const ok = std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "_./-+=:,@%^", c) != null;
        if (!ok) plain = false;
    }
    if (plain) return w;
    return expand.quote(a, w);
}

/// One shell process: its arguments after its name, environment, input and files.
pub const Config = struct {
    argv: []const Bytes,
    name: Bytes,
    stdin: Bytes,
    env: []const utils.Entry,
    tree: ?*files.Volume,
    access: files.Access,
    /// A volume directory that stands for `/tmp`, or empty.
    tmp: Bytes = "",
    /// Utilities the shell provides that PATH searches skip, as a host without them would.
    hidden: []const Bytes = &.{},
    fuel: u64,
    memory: u32,
    host: ?Host,
};

/// A finished process. Both streams belong to the caller's allocator.
pub const Result = struct {
    stdout: []u8,
    stderr: []u8,
    status: u8,
    /// The untrapped signal that ended the shell after its EXIT trap, or 0.
    signal: u8 = 0,
    /// The virtual nanoseconds until the last process that held stdout or stderr ended.
    elapsed_ns: u64 = 0,
    /// A bound ended the script: its fuel, its memory or a fixed cap, such as 64 MiB of capture.
    limited: bool = false,
    /// The main process's fuel at its end, which a caller that lent it the fuel takes back.
    fuel_left: u64 = 0,
};

/// A buffer of `len` bytes whose pages stay untouched until used. In safe builds `alloc` fills
/// all of them with 0xaa, and `free` fills them again, which cost 12 ms and 32 MiB of RSS before
/// a script's first command and 7 MiB of writes per utility call.
pub fn reserve(gpa: Allocator, len: usize) Error![]u8 {
    assert(len > 0);
    const ptr = gpa.rawAlloc(len, .@"1", @returnAddress()) orelse return error.OutOfMemory;
    const buf = ptr[0..len];
    assert(buf.len == len);
    return buf;
}

/// Frees a buffer from `reserve`.
pub fn unreserve(gpa: Allocator, buf: []u8) void {
    assert(buf.len > 0);
    gpa.rawFree(buf, .@"1", @returnAddress());
}

/// Makes room for `more` bytes past the end of `list`, at least doubling its capacity, in
/// raw memory that safe builds do not fill. A capture grows this way by megabytes.
fn growRaw(gpa: Allocator, list: *std.ArrayList(u8), more: usize) Error!void {
    assert(more > 0);
    assert(list.items.len <= list.capacity);
    const len = list.items.len;
    if (list.capacity - len >= more) return;
    const want = @max(len + more, list.capacity * 2, 256);
    const old = list.allocatedSlice();
    if (old.len > 0) if (gpa.rawRemap(old, .@"1", want, @returnAddress())) |p| {
        list.items = p[0..len];
        list.capacity = want;
        return;
    };
    const p = gpa.rawAlloc(want, .@"1", @returnAddress()) orelse return error.OutOfMemory;
    @memcpy(p[0..len], list.items);
    if (old.len > 0) gpa.rawFree(old, .@"1", @returnAddress());
    list.items = p[0..len];
    list.capacity = want;
    assert(list.capacity - list.items.len >= more);
}

/// Appends `bytes` to `list` through `growRaw`.
fn appendRaw(gpa: Allocator, list: *std.ArrayList(u8), bytes: Bytes) Error!void {
    assert(bytes.len <= max_len);
    if (bytes.len == 0) return;
    try growRaw(gpa, list, bytes.len);
    list.appendSliceAssumeCapacity(bytes);
}

/// Frees the buffer of `list`, which `growRaw` grew, without the fill of safe builds.
fn freeRaw(gpa: Allocator, list: *std.ArrayList(u8)) void {
    assert(list.items.len <= list.capacity);
    const old = list.allocatedSlice();
    if (old.len > 0) gpa.rawFree(old, .@"1", @returnAddress());
    list.* = .empty;
}

/// The bytes of `list` as a slice that `unreserve` frees, and an empty list.
fn ownRaw(gpa: Allocator, list: *std.ArrayList(u8)) Error![]u8 {
    assert(list.items.len <= list.capacity);
    const len = list.items.len;
    if (len == 0) {
        freeRaw(gpa, list);
        return &.{};
    }
    const old = list.allocatedSlice();
    const shrunk = if (old.len == len) old.ptr else gpa.rawRemap(old, .@"1", len, @returnAddress());
    const out = if (shrunk) |p| p[0..len] else blk: {
        const p = gpa.rawAlloc(len, .@"1", @returnAddress()) orelse return error.OutOfMemory;
        @memcpy(p[0..len], list.items);
        gpa.rawFree(old, .@"1", @returnAddress());
        break :blk p[0..len];
    };
    list.* = .empty;
    assert(out.len == len);
    return out;
}

/// Runs a shell process to its end.
pub fn process(gpa: Allocator, config: Config) Error!Result {
    const proc = try Process.create(gpa, config);
    defer proc.destroy();
    const ended = proc.advance(null);
    assert(ended);
    return proc.result();
}

/// A shell process that runs in slices of steps, so a host keeps control between them. Its
/// state lives on the heap, since its shell, kernel and main process point at each other.
pub const Process = struct {
    gpa: Allocator,
    scratch: []u8,
    stdin: In,
    sh: Shell,
    kernel: jobs.Kernel,
    main: jobs.Proc,
    /// The fuel that every process of the script spends, as `Shell.fuel` points to it.
    fuel: u64,
    /// True once the script reached its end or failed before its first step.
    ended: bool = false,
    /// A bound ended the main process, as `Result.limited` reports.
    limited: bool = false,

    /// Starts the process: its arguments, environment and program, but no step of it.
    pub fn create(gpa: Allocator, config: Config) Error!*Process {
        const self = try gpa.create(Process);
        errdefer gpa.destroy(self);
        // Half the budget is scratch that each command releases, and half holds the state.
        const scratch = try reserve(gpa, config.memory / 2);
        errdefer unreserve(gpa, scratch);
        const stdout = try gpa.create(Out);
        stdout.* = .{ .kind = .capture };
        const stderr = try gpa.create(Out);
        stderr.* = .{ .kind = .capture };
        self.* = .{
            .gpa = gpa,
            .scratch = scratch,
            .stdin = .{ .data = config.stdin },
            .sh = .{
                .gpa = gpa,
                .temp = .init(scratch),
                .ast = .init(gpa),
                .env = .{ .vars = .{ .gpa = gpa }, .cwd = &.{}, .arg0 = &.{} },
                .tree = config.tree,
                .access = config.access,
                .tmp = config.tmp,
                .hidden = config.hidden,
                .host = config.host,
                .stdout = stdout,
                .stderr = stderr,
                .stdin = undefined,
                .fuel = &self.fuel,
                .memory = config.memory,
            },
            .kernel = .{ .gpa = gpa },
            .fuel = config.fuel,
            .main = .{ .sh = undefined, .pid = jobs.main_pid, .ppid = jobs.parent_pid },
        };
        const sh = &self.sh;
        sh.stdin = &self.stdin;
        self.main.sh = sh;
        errdefer self.release();
        sh.env.cwd = try gpa.dupe(u8, config.access.cwd);
        sh.env.arg0 = try gpa.dupe(u8, config.name);
        try self.kernel.procs.append(gpa, &self.main);
        sh.kernel = &self.kernel;
        sh.proc = &self.main;
        sh.env.fds[0] = .{ .in = &self.stdin };
        sh.env.fds[1] = .{ .out = stdout };
        sh.env.fds[2] = .{ .out = stderr };
        for (config.env) |e| {
            const v = try sh.env.vars.ensure(e.name);
            try sh.env.vars.setScalar(v, e.value);
            v.attrs.exported = true;
        }
        // Sleeps advance the clock from the volume's time, so file times follow them.
        sh.now = sh.clockNow();
        self.kernel.start_ns = sh.now;
        if (launch(sh, config.argv)) |status| {
            sh.status = status;
            self.ended = true;
        }
        assert(self.kernel.procs.items.len == 1);
        return self;
    }

    /// Runs at most `steps` steps over every process, or all of them when null. Returns true
    /// once the script reached its end.
    pub fn advance(self: *Process, steps: ?u64) bool {
        assert(steps == null or steps.? > 0);
        if (self.ended) return true;
        const sh = &self.sh;
        self.kernel.steps = steps;
        const ended = jobs.schedule(sh) catch |e| ended: {
            sh.report("{s}", .{switch (e) {
                error.Limit => "resource limit reached",
                error.OutOfMemory => "out of memory",
                else => "internal error",
            }});
            while (sh.frames.items.len > 0) sh.pop();
            sh.status = 2;
            self.limited = e == error.Limit or e == error.OutOfMemory;
            break :ended true;
        };
        self.ended = ended;
        assert(self.ended or self.kernel.steps.? == 0 or self.kernel.asking() != null);
        return ended;
    }

    /// The streams and status of an ended process. Both streams belong to the caller.
    pub fn result(self: *Process) Error!Result {
        assert(self.ended);
        const sh = &self.sh;
        self.kernel.ended(&self.main);
        const sig = sh.signal_end;
        const killed = sig > 0 and sig < 128 and sh.status == 128 + sig;
        return .{
            .signal = if (killed) @intCast(sig) else 0,
            .stdout = try ownRaw(self.gpa, &sh.stdout.data),
            .stderr = try ownRaw(self.gpa, &sh.stderr.data),
            .status = sh.status,
            .elapsed_ns = @intCast(self.kernel.end_ns - self.kernel.start_ns),
            .limited = self.limited,
            .fuel_left = sh.fuel.*,
        };
    }

    /// Frees the process, ended or not.
    pub fn destroy(self: *Process) void {
        const gpa = self.gpa;
        const scratch = self.scratch;
        self.release();
        unreserve(gpa, scratch);
        gpa.destroy(self);
    }

    fn release(self: *Process) void {
        const gpa = self.gpa;
        if (self.main.report) |r| gpa.free(r);
        self.main.targets.deinit(gpa);
        self.kernel.deinit();
        self.sh.deinit();
    }
};

/// Sets up the program `argv` names. Returns the status of a process that ends before its
/// first step, or null when the program is ready to run.
fn launch(sh: *Shell, argv: []const Bytes) ?u8 {
    assert(sh.frames.items.len <= max_frames);
    assert(sh.timeout_count <= max_timeouts);
    const usage = argv.len > 0 and argv[0][0] == '-';
    const l = (sh.launch(argv) catch return 2) orelse return if (usage) 2 else 127;
    if (l.fail) |n| return n;
    sh.env.options = l.options;
    sh.env.mode_c = l.mode_c;
    sh.env.script = l.script;
    const name = sh.gpa.dupe(u8, l.name) catch return 2;
    sh.gpa.free(sh.env.arg0);
    sh.env.arg0 = name;
    for (l.rest) |arg| {
        const copy = sh.gpa.dupe(u8, arg) catch return 2;
        sh.env.positional.append(sh.gpa, copy) catch return 2;
    }
    sh.defaults() catch return 2;
    sh.pushProgram(l.src, .main) catch return 2;
    sh.feedProgram(l);
    sh.startInteractive(l) catch return 2;
    return null;
}
