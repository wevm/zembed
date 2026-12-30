//! The shell's processes: background jobs and the scheduler that runs them. bash 5.3
//! Reference Manual, sections 3.2.4 (lists), 3.7.6 (signals) and chapter 7 (job control).
//!
//! An asynchronous list runs as a process of its own: a copy of the shell's state with its
//! own frames, which runs the list's text. Processes share the volume and the descriptors
//! they inherit. The scheduler runs one process until it blocks in `sleep`, `wait`, or a
//! substitution whose output a job still writes, then the lowest blocked-free pid. When all
//! block, virtual time moves to the earliest `sleep` that ends. No host process or thread
//! takes part, so a run is deterministic: the order of output matches what bash prints when
//! each job's sleeps order it.
//!
//! Signals between processes follow bash's rules: a trapped signal waits for the `sleep`
//! that a process blocks in and interrupts `wait`, and an untrapped signal ends the process.
//! A signal to a pid whose process runs a subshell or nested shell waits until it returns.
const std = @import("std");
const assert = std.debug.assert;
const interp = @import("interp.zig");
const printer = @import("print.zig");
const expand = @import("expand.zig");
const syntax = @import("syntax.zig");
const name_map = @import("names.zig");
const files = @import("files");
const builtins = @import("builtins.zig");
const metadata = @import("meta.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;

/// The pid of the shell a case starts, and of its parent.
pub const main_pid: u32 = 4242;
pub const parent_pid: u32 = 1;
/// The most processes the kernel holds at once, finished or not.
pub const max_procs = 256;
/// The most signals that wait for a pid's subshell to return.
const max_pending = 64;
/// The steps a process takes before another may run, and the virtual time they count as.
const quantum: u32 = 4096;
const quantum_ns: i64 = 10_000_000;
/// The scratch bytes a job's commands use, at most. A utility's buffers come from the heap.
const job_scratch: u32 = 2 << 20;
/// A simulation's root module declares `shell_schedule` to pick the next process and the
/// steps it takes before it yields (tests/sim/shell.zig). No shipped root declares it, so
/// shipped builds keep the fixed order.
const sim = @hasDecl(@import("root"), "shell_schedule");

/// What a process does now.
pub const State = union(enum) {
    run,
    /// It sleeps until this time, in nanoseconds.
    sleep: i64,
    /// It runs `wait`, for `targets` or every child.
    wait,
    /// It ends a substitution whose output another process still writes.
    hold: *interp.Out,
    /// It reads a pipe that another process still writes.
    read: *Pipe,
    /// It writes a pipeline's pipe that holds `park_bytes` unread, until a reader drains it,
    /// blocks on it, or closes it.
    write: *Pipe,
    /// It started the pipeline stage that writes this pipe, and waits while that stage runs.
    feed: *Pipe,
    /// It waits for the pipeline stage with this pid to end.
    join: u32,
    /// A stop signal stopped it until SIGCONT.
    stopped: u8,
    /// Its command waits for the host's answer, and so does every other process.
    host,
    done,
};

/// One process: the main shell or a job.
pub const Proc = struct {
    sh: *Shell,
    pid: u32,
    /// The pid of the shell that started the job, whose job table lists it.
    ppid: u32,
    job: u32 = 0,
    /// The job's commands as `jobs` prints them, and the text the job runs.
    text: []u8 = &.{},
    state: State = .run,
    /// What a stopped process does again when SIGCONT continues it.
    before: State = .run,
    status: u8 = 0,
    /// The untrapped signal that ended the process.
    sig: u32 = 0,
    /// When the process ended, for the clock of a shell that waits for it.
    end_ns: i64 = 0,
    scratch: []u8 = &.{},
    stdin: interp.In = .{ .data = "" },
    /// The pids a `wait` waits for. Empty waits for every child.
    targets: std.ArrayList(u32) = .empty,
    /// `wait -n`: the first target that ends.
    any: bool = false,
    /// `wait -p NAME`: the variable that takes the pid `wait` reports.
    report: ?[]u8 = null,
    /// `jobs` reported the job as done, or `disown` removed it.
    gone: bool = false,
    /// The steps since the process last blocked.
    steps: u32 = 0,
    /// Every process blocked, so its read takes what the pipe holds.
    forced: bool = false,
    /// It reads one line, which returns once the pipe holds a newline.
    line: bool = false,
    /// It reads what the pipe holds, which returns once the pipe holds a byte.
    some: bool = false,
    /// It left this many bytes unread, which returns once the pipe holds more.
    past: ?u32 = null,
    /// A process substitution's command, which `jobs` does not list and `wait` waits for.
    psub: bool = false,
    /// The bytes its standard input reads, which the process owns.
    input: []u8 = &.{},
    /// A foreground nested shell, whose command counted as a child when it started.
    foreground: bool = false,
    /// It waits for a foreground job, which a trapped signal does not interrupt and whose
    /// end decides whether an untrapped SIGINT ends the shell.
    fg_wait: bool = false,
    /// SIGINT reached it while it waited for a foreground job.
    fg_int: bool = false,
    /// The trapped signal that ended its blocked `read`, or 0.
    interrupt: u8 = 0,
    /// A coprocess's name, whose variables the shell unsets when it reaps the process.
    coproc_name: [max_coproc_name]u8 = undefined,
    coproc_len: u8 = 0,
    /// The pipeline pipe this stage reads, whose writers it closes when it ends.
    closes: ?*Pipe = null,
};

/// The longest coprocess name whose variables a reap unsets.
const max_coproc_name = 64;

/// A pipe between processes: a coprocess's, a named pipe's, or one between pipeline stages,
/// whose `out.pipe` is set. Writers append to `out`, and readers share `in`, whose position
/// marks what they consumed. A pipeline's pipe drops the consumed bytes as it drains.
pub const Pipe = struct {
    out: interp.Out = .{ .kind = .capture, .shared = true },
    in: interp.In = .{ .data = "", .shared = true },
    /// The named pipe's absolute path, or empty for a coprocess's pipe.
    path: []u8 = &.{},
    /// The times a writer opened the named pipe, and the count a reader last saw.
    opens: u32 = 0,
    seen: u32 = 0,
};

/// The most pipes a run holds.
const max_pipes = 64;
/// The unread bytes at which a pipeline stage that writes parks before its next command, as
/// a write to a full 64 KiB Linux pipe blocks.
pub const park_bytes = 64 << 10;

const Pending = struct { pid: u32, sig: u32 };

/// The status of a child a `wait` reaped, which a later `wait` for its pid returns.
const Saved = struct { pid: u32, ppid: u32, status: u8 };

/// The processes of one shell run and the signals that wait for them.
pub const Kernel = struct {
    gpa: Allocator,
    procs: std.ArrayList(*Proc) = .empty,
    next_pid: u32 = main_pid + 1,
    pending: std.ArrayList(Pending) = .empty,
    saved: std.ArrayList(Saved) = .empty,
    pipes: std.ArrayList(*Pipe) = .empty,
    /// The virtual time the main process started at.
    start_ns: i64 = 0,
    /// The virtual time the last process that held the main stdout or stderr ended at.
    end_ns: i64 = 0,
    /// The steps left in this slice over every process, or null for no slice.
    steps: ?u64 = null,

    /// Records `p`'s end when it holds the main process's stdout or stderr, as a reader
    /// of both streams waits for every writer to close them.
    pub fn ended(k: *Kernel, p: *Proc) void {
        assert(k.procs.items.len > 0);
        const main = k.procs.items[0];
        assert(main.pid == main_pid);
        const holds = p == main or p.sh.writesTo(main.sh.stdout) or
            p.sh.writesTo(main.sh.stderr);
        if (holds) k.end_ns = @max(k.end_ns, @max(k.start_ns, p.sh.clockNow()));
        assert(k.end_ns >= k.start_ns or !holds);
    }

    /// The process whose command waits for the host's answer, if any.
    pub fn asking(k: *const Kernel) ?*Proc {
        assert(k.procs.items.len <= max_procs);
        for (k.procs.items) |p| if (p.state == .host) return p;
        return null;
    }

    /// Returns a new pid, as a fork takes one.
    pub fn newPid(k: *Kernel) u32 {
        assert(k.next_pid > main_pid);
        k.next_pid += 1;
        assert(k.next_pid < std.math.maxInt(u32));
        return k.next_pid - 1;
    }

    /// Frees every job. The main process belongs to its caller.
    pub fn deinit(k: *Kernel) void {
        assert(k.procs.items.len <= max_procs);
        assert(k.pending.items.len <= max_pending);
        // Pipeline stages read inputs their pipelines own, which go first.
        for (k.procs.items) |p| if (p.pid == main_pid or p.state != .done) p.sh.releaseStages();
        for (k.procs.items) |p| {
            if (p.pid == main_pid) continue;
            free(k, p);
        }
        k.procs.deinit(k.gpa);
        k.pending.deinit(k.gpa);
        k.saved.deinit(k.gpa);
        for (k.pipes.items) |pipe| {
            pipe.out.data.deinit(k.gpa);
            k.gpa.free(pipe.path);
            k.gpa.destroy(pipe);
        }
        k.pipes.deinit(k.gpa);
        k.* = undefined;
    }
};

fn free(k: *Kernel, p: *Proc) void {
    assert(p.pid != main_pid);
    assert(k.procs.items.len > 0);
    if (p.state == .done) {
        if (k.saved.items.len >= max_procs) _ = k.saved.orderedRemove(0);
        k.saved.append(k.gpa, .{ .pid = p.pid, .ppid = p.ppid, .status = p.status }) catch {};
    }
    if (p.state != .done) p.sh.release();
    if (p.report) |r| k.gpa.free(r);
    p.targets.deinit(k.gpa);
    interp.unreserve(k.gpa, p.scratch);
    k.gpa.free(p.text);
    k.gpa.free(p.input);
    k.gpa.destroy(p);
}

/// Whether any process besides `self` has not ended, so blocking can let it run.
fn others(k: *Kernel, self: *Proc) bool {
    assert(k.procs.items.len <= max_procs);
    assert(self.pid >= main_pid);
    for (k.procs.items) |p| {
        if (p != self and p.state != .done) return true;
    }
    return false;
}

/// Starts the asynchronous list `cmds` as a job and sets `$!` to its pid.
pub fn spawn(sh: *Shell, cmds: []const syntax.Command) Error!?*Proc {
    assert(cmds.len > 0);
    const k = sh.kernel.?;
    assert(k.procs.items.len <= max_procs);
    if (k.procs.items.len >= max_procs) {
        sh.report("fork: retry: Resource temporarily unavailable", .{});
        sh.status = 254;
        return null;
    }
    const gpa = sh.gpa;
    const text = try gpa.dupe(u8, try printer.job(sh.alloc(), cmds));
    errdefer gpa.free(text);
    const p = try gpa.create(Proc);
    errdefer gpa.destroy(p);
    const scratch = try interp.reserve(gpa, @min(job_scratch, sh.memory / 8));
    errdefer interp.unreserve(gpa, scratch);
    p.* = .{ .sh = undefined, .pid = 0, .ppid = sh.env.pid, .text = text, .scratch = scratch };
    p.sh = try sh.fork(scratch, &p.stdin);
    errdefer p.sh.release();
    p.pid = p.sh.env.pid;
    p.job = nextJob(k, sh.env.pid);
    p.sh.env.exec = cmds.len == 1 and cmds[0].kind == .simple;
    if (p.sh.env.exec) {
        // The job's one command runs in place of the forked shell, which runs no ERR trap.
        if (p.sh.env.traps[interp.trap_err]) |t| sh.gpa.free(t);
        p.sh.env.traps[interp.trap_err] = null;
    }
    if (!sh.env.options.monitor) {
        // An asynchronous list ignores SIGINT and SIGQUIT without job control.
        p.sh.env.async_ignored |= (1 << 2) | (1 << 3);
    } else p.sh.env.pgid = p.pid;
    p.sh.proc = p;
    try k.procs.append(gpa, p);
    errdefer _ = k.procs.pop();
    try p.sh.startJob(text, cmds[0].line);
    sh.last_bg = p.pid;
    assert(p.pid > main_pid);
    return p;
}

/// Runs a nested shell as a foreground job of its own, which the shell waits for, so a
/// stop signal stops only the job and `fg` or `kill` reach it later, and a signal that
/// ends the shell leaves it running. Returns false when the shell runs it in place: in a
/// subshell, in a process that runs only this command, or in a job under job control.
pub fn runForeground(sh: *Shell, cmd: *const syntax.Command, argv: []const Bytes) Error!bool {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const k = sh.kernel orelse return false;
    const self = sh.proc orelse return false;
    if (sh.env.options.monitor) {
        if (self.pid != main_pid or sh.env.pid != main_pid) return false;
    }
    // A process that runs only this command becomes the nested shell, as bash execs it.
    if (sh.env.pid != self.pid or sh.env.exec) return false;
    if (k.procs.items.len >= max_procs) return false;
    const a = sh.alloc();
    var run: std.ArrayList(u8) = .empty;
    for (argv, 0..) |arg, i| {
        if (i > 0) try run.append(a, ' ');
        try run.appendSlice(a, try expand.quote(a, arg));
    }
    const gpa = sh.gpa;
    const text = try gpa.dupe(u8, try printer.job(a, &.{cmd.*}));
    errdefer gpa.free(text);
    const p = try gpa.create(Proc);
    errdefer gpa.destroy(p);
    const scratch = try interp.reserve(gpa, @min(job_scratch, sh.memory / 8));
    errdefer interp.unreserve(gpa, scratch);
    p.* = .{ .sh = undefined, .pid = 0, .ppid = sh.env.pid, .text = text, .scratch = scratch };
    p.sh = try sh.fork(scratch, &p.stdin);
    errdefer p.sh.release();
    p.pid = p.sh.env.pid;
    p.job = nextJob(k, sh.env.pid);
    p.sh.env.exec = true;
    if (sh.env.options.monitor) p.sh.env.pgid = p.pid;
    p.foreground = true;
    try giveInput(sh, p);
    // The shell ran the DEBUG trap and traced the command, which the job runs as given.
    if (p.sh.env.traps[interp.trap_debug]) |t| gpa.free(t);
    p.sh.env.traps[interp.trap_debug] = null;
    p.sh.env.options.xtrace = false;
    p.sh.proc = p;
    try k.procs.append(gpa, p);
    errdefer _ = k.procs.pop();
    try p.sh.startJob(run.items, cmd.line);
    self.fg_wait = true;
    self.targets.clearRetainingCapacity();
    try self.targets.append(gpa, p.pid);
    self.any = false;
    self.state = .wait;
    assert(p.pid > main_pid);
    return true;
}

/// Gives a foreground job the shell's standard input: a pipe it shares, or a copy of
/// what is left of other input, which the command's redirection frees once it returns.
fn giveInput(sh: *Shell, p: *Proc) Error!void {
    assert(p.pid > main_pid);
    assert(p.input.len == 0);
    const open = sh.env.fds[0] orelse return;
    if (open != .in or open.in.shared) {
        p.sh.env.fds[0] = open;
        return;
    }
    const in = open.in;
    p.input = try sh.gpa.dupe(u8, in.data[@min(in.pos, in.data.len)..]);
    p.stdin = .{ .data = p.input };
    p.sh.env.fds[0] = .{ .in = &p.stdin };
}

/// Starts the command of a `>(cmd)` process substitution on `input`, which it then owns,
/// and sets `$!` to its pid. bash's process_substitute forks it the same way.
pub fn spawnText(sh: *Shell, text: Bytes, input: []u8) Error!void {
    assert(text.len <= std.math.maxInt(u32));
    assert(sh.kernel != null);
    const p = try substitute(sh, text, 1);
    p.input = input;
    p.stdin = .{ .data = input };
    assert(p.pid > main_pid);
}

/// Starts the command of a `<(cmd)` process substitution, which runs beside the shell
/// and writes to the pipe it returns. Readers of the pipe wait for its line or its end.
pub fn spawnReader(sh: *Shell, text: Bytes) Error!*Pipe {
    assert(text.len <= std.math.maxInt(u32));
    const k = sh.kernel.?;
    const pipe = try newPipe(k);
    pipe.in.pipe = true;
    const p = try substitute(sh, text, sh.line);
    try giveInput(sh, p);
    p.sh.env.fds[1] = .{ .out = &pipe.out };
    // Unlike an asynchronous list, the substitution keeps the loops around it, which
    // `break` and `continue` leave by ending it.
    p.sh.loops = sh.loops;
    // Without job control a process substitution is an asynchronous list, which ignores
    // SIGINT and SIGQUIT, and with it the substitution ignores the terminal stop signals.
    if (sh.env.options.monitor) p.sh.env.tty_ignored = true;
    if (!sh.env.options.monitor) p.sh.env.async_ignored |= (1 << 2) | (1 << 3);
    assert(pipe.out.shared);
    return pipe;
}

/// Starts the pipeline stage `cmd` as a process that writes `pipe` and reads `input`, or the
/// shell's standard input when null. It holds no job number, leaves `$!` alone, and runs the
/// parsed command, which the pipeline keeps until it reaps the stage. Null when the kernel
/// holds `max_procs` processes, and the shell then runs the stage itself.
pub fn spawnStage(sh: *Shell, cmd: *const syntax.Command, input: ?*interp.In, pipe: *Pipe) Error!?*Proc {
    assert(pipe.out.pipe);
    assert(cmd.redirects.len <= std.math.maxInt(u32));
    const k = sh.kernel.?;
    assert(k.procs.items.len <= max_procs);
    if (k.procs.items.len >= max_procs) return null;
    const gpa = sh.gpa;
    const p = try gpa.create(Proc);
    errdefer gpa.destroy(p);
    const scratch = try interp.reserve(gpa, @min(job_scratch, sh.memory / 8));
    errdefer interp.unreserve(gpa, scratch);
    p.* = .{
        .sh = undefined,
        .pid = 0,
        .ppid = sh.env.pid,
        .scratch = scratch,
        .gone = true,
        .foreground = true,
    };
    p.sh = try sh.fork(scratch, &p.stdin);
    errdefer p.sh.release();
    p.pid = p.sh.env.pid;
    p.sh.env.fds[0] = if (input) |i| .{ .in = i } else sh.env.fds[0];
    p.sh.env.fds[1] = .{ .out = &pipe.out };
    if (cmd.next == .pipe_both) p.sh.env.fds[2] = .{ .out = &pipe.out };
    if (input) |i| if (i.shared) {
        p.closes = pipeOf(i);
    };
    p.sh.proc = p;
    try k.procs.append(gpa, p);
    errdefer _ = k.procs.pop();
    try p.sh.startStage(sh, cmd);
    assert(p.pid > main_pid);
    return p;
}

/// Opens a pipe between pipeline stages, whose writer receives SIGPIPE past `limit` bytes.
/// Null when the run holds `max_pipes` pipes, and the stages then run one after another.
pub fn openPipe(sh: *Shell, limit: u32) Error!?*Pipe {
    const k = sh.kernel.?;
    assert(limit > 0);
    if (k.pipes.items.len >= max_pipes) return null;
    const pipe = try newPipe(k);
    pipe.out.pipe = true;
    pipe.out.limit = limit;
    pipe.in.pipe = true;
    assert(pipe.out.shared);
    return pipe;
}

/// Frees a pipeline's pipe once its stages ended.
pub fn closePipe(sh: *Shell, pipe: *Pipe) void {
    const k = sh.kernel.?;
    assert(pipe.out.pipe);
    for (k.pipes.items, 0..) |q, i| if (q == pipe) {
        _ = k.pipes.orderedRemove(i);
        break;
    };
    pipe.out.data.deinit(k.gpa);
    k.gpa.destroy(pipe);
}

/// Marks that a pipeline pipe's last reader closed it, so a writer's next write raises
/// SIGPIPE, and syncs `in` with the bytes the pipe holds and whether its writer overflowed.
pub fn closeReader(in: *interp.In) void {
    if (!in.shared) return;
    const pipe = pipeOf(in);
    if (!pipe.out.pipe) return;
    sync(pipe);
    pipe.out.closed = true;
}

/// Points a pipeline pipe's read end at what it holds, and carries the writer's overflow.
fn sync(pipe: *Pipe) void {
    assert(pipe.in.shared);
    pipe.in.data = pipe.out.data.items;
    pipe.in.overflowed = pipe.out.overflowed;
}

/// The pipeline pipe that `out` writes, or null for any other target.
fn stagePipe(out: *interp.Out) ?*Pipe {
    if (!out.shared or !out.pipe) return null;
    const pipe: *Pipe = @alignCast(@fieldParentPtr("out", out));
    assert(pipe.in.shared);
    return pipe;
}

/// Parks `sh` before a simple command while its standard output or error is a pipeline's
/// pipe that holds `park_bytes` unread for a reader that can take them, as a write to a full
/// pipe blocks. Returns whether it parked.
pub fn writeBlocks(sh: *Shell) bool {
    const k = sh.kernel orelse return false;
    const self = sh.proc.?;
    assert(self.state == .run);
    for ([_]u32{ 1, 2 }) |fd| {
        const open = sh.env.fds[fd] orelse continue;
        if (open != .out) continue;
        const pipe = stagePipe(open.out) orelse continue;
        if (writable(k, self, pipe)) continue;
        self.state = .{ .write = pipe };
        return true;
    }
    assert(self.state == .run);
    return false;
}

/// Whether a writer of `pipe` goes on: the pipe holds fewer than `park_bytes` unread once
/// it drops what its readers consumed, its readers closed it, or a reader blocks on it for
/// more than it holds, as `wc` blocks until the writers end.
fn writable(k: *Kernel, self: *Proc, pipe: *Pipe) bool {
    assert(pipe.out.pipe);
    compact(pipe);
    if (pipe.out.closed) return true;
    if (pipe.out.data.items.len -| pipe.in.pos < park_bytes) return true;
    for (k.procs.items) |p| {
        if (p == self or p.state != .read or p.state.read != pipe) continue;
        if (!readable(k, p, pipe)) return true;
    }
    return false;
}

/// Drops the bytes a pipeline pipe's readers consumed once they reach `park_bytes` or all it
/// holds, so each byte moves at most once per `park_bytes` the readers take.
fn compact(pipe: *Pipe) void {
    assert(pipe.out.pipe);
    const data = &pipe.out.data;
    const used: u32 = @intCast(@min(pipe.in.pos, data.items.len));
    if (used == 0) return;
    if (used < park_bytes and used < data.items.len) return;
    const rest = data.items.len - used;
    @memmove(data.items[0..rest], data.items[used..]);
    data.items.len = rest;
    pipe.in.pos = 0;
    pipe.in.data = data.items;
    assert(pipe.in.pos <= pipe.in.data.len);
}

/// Blocks `sh` while the pipeline stage it started to write `pipe` still runs, so the stage
/// goes first until it parks, waits or ends, as when the stages ran one after another.
/// Returns whether it blocked.
pub fn feed(sh: *Shell, pipe: *Pipe) bool {
    const k = sh.kernel.?;
    const self = sh.proc.?;
    assert(self.state == .run);
    if (!feeding(k, self, pipe)) return false;
    self.state = .{ .feed = pipe };
    return true;
}

/// Whether a process that writes `pipe` runs or sleeps.
fn feeding(k: *Kernel, self: *Proc, pipe: *Pipe) bool {
    assert(pipe.out.pipe);
    assert(k.procs.items.len > 0);
    for (k.procs.items) |p| {
        if (p == self) continue;
        const runs = p.state == .run or p.state == .sleep;
        if (runs and p.sh.writesTo(&pipe.out)) return true;
    }
    return false;
}

/// Returns the status of the pipeline stage `pid` once it ended, and reaps it, or blocks `sh`
/// until it ends and returns null. Its end counts as a child's for the CHLD trap, as it
/// counts when the shell runs the stage itself.
pub fn reapStage(sh: *Shell, pid: u32) ?u8 {
    const k = sh.kernel.?;
    const self = sh.proc.?;
    assert(self.state == .run);
    const p = find(k, pid).?;
    if (p.state != .done) {
        self.state = .{ .join = pid };
        return null;
    }
    const status = p.status;
    reapPid(k, pid);
    sh.childEnded();
    return status;
}

/// Ends the pipeline stage `pid` at once, as the shell does when it leaves the pipeline
/// early, and reaps it. Its writes and reads end with it.
pub fn killStage(sh: *Shell, pid: u32) void {
    const k = sh.kernel.?;
    const p = find(k, pid) orelse return;
    if (p.state != .done) {
        p.sh.abort();
        p.state = .run;
        finish(k, p);
    }
    reapPid(k, pid);
}

/// Forks a process substitution's process to run `text` from `line`, and sets `$!`.
fn substitute(sh: *Shell, text: Bytes, line: u32) Error!*Proc {
    assert(text.len <= std.math.maxInt(u32));
    const k = sh.kernel.?;
    assert(k.procs.items.len <= max_procs);
    if (k.procs.items.len >= max_procs) return error.Limit;
    const gpa = sh.gpa;
    const p = try gpa.create(Proc);
    errdefer gpa.destroy(p);
    const owned = try gpa.dupe(u8, text);
    errdefer gpa.free(owned);
    const scratch = try interp.reserve(gpa, @min(job_scratch, sh.memory / 8));
    errdefer interp.unreserve(gpa, scratch);
    p.* = .{ .sh = undefined, .pid = 0, .ppid = sh.env.pid, .text = owned, .scratch = scratch };
    p.sh = try sh.fork(scratch, &p.stdin);
    errdefer p.sh.release();
    p.pid = p.sh.env.pid;
    p.psub = true;
    // A process substitution runs asynchronously, so `trap -p` lists none of the traps.
    for (&p.sh.env.inherited) |*t| {
        if (t.*) |old| gpa.free(old);
        t.* = null;
    }
    p.sh.proc = p;
    try k.procs.append(gpa, p);
    errdefer _ = k.procs.pop();
    try p.sh.startJob(owned, line);
    sh.last_bg = p.pid;
    assert(p.pid > main_pid);
    return p;
}

fn newPipe(k: *Kernel) Error!*Pipe {
    assert(k.pipes.items.len <= max_pipes);
    if (k.pipes.items.len >= max_pipes) return error.Limit;
    const pipe = try k.gpa.create(Pipe);
    errdefer k.gpa.destroy(pipe);
    pipe.* = .{};
    try k.pipes.append(k.gpa, pipe);
    assert(pipe.out.shared);
    return pipe;
}

/// Starts `cmd` as a coprocess: a job whose output and input are pipes the shell holds.
pub fn coproc(sh: *Shell, cmd: *const syntax.Command) Error!void {
    assert(cmd.coproc != null);
    const k = sh.kernel.?;
    const name = cmd.coproc.?;
    if (name.len > 0 and !syntax.isName(name)) {
        sh.line = cmd.line;
        sh.report("`{s}': not a valid identifier", .{name});
        sh.status = 1;
        return;
    }
    const out = try newPipe(k);
    const in = try newPipe(k);
    var copy = cmd.*;
    copy.coproc = null;
    copy.next = .end;
    const p = try spawn(sh, (&copy)[0..1]) orelse return;
    p.sh.env.fds[1] = .{ .out = &out.out };
    p.sh.env.fds[0] = .{ .in = &in.in };
    const shown = if (name.len == 0) "COPROC" else name;
    try sh.bindCoproc(shown, .{ .in = &out.in }, .{ .out = &in.out }, p.pid);
    if (shown.len <= max_coproc_name) {
        @memcpy(p.coproc_name[0..shown.len], shown);
        p.coproc_len = @intCast(shown.len);
    }
    assert(p.pid > main_pid);
}

/// Returns the named pipe at `path`, or null when the path names none.
pub fn fifo(sh: *Shell, path: Bytes) Error!?*Pipe {
    const k = sh.kernel orelse return null;
    assert(path.len > 0);
    assert(k.pipes.items.len <= max_pipes);
    if (k.pipes.items.len == 0) return null;
    const full = try sh.resolve(sh.alloc(), path);
    for (k.pipes.items) |pipe| {
        if (pipe.path.len > 0 and eql(pipe.path, full)) return pipe;
    }
    return null;
}

/// Returns a new empty pipe for `path` when the volume holds a named pipe there that an
/// earlier run made, since a pipe's bytes end with the run that opened it.
pub fn reopen(sh: *Shell, path: Bytes) Error!?*Pipe {
    const k = sh.kernel orelse return null;
    assert(path.len > 0);
    const found = sh.lstat(sh.alloc(), path) orelse return null;
    if (found.meta.mode & files.mode_type != files.mode_fifo) return null;
    const full = try sh.gpa.dupe(u8, try sh.resolve(sh.alloc(), path));
    errdefer sh.gpa.free(full);
    const pipe = try newPipe(k);
    pipe.path = full;
    assert(pipe.out.data.items.len == 0);
    return pipe;
}

/// Moves the names of `argv` into `names` and returns the last mode option's text, or null
/// for none. Returns `error.Usage` once it reported an option that `mkfifo` lacks.
fn fifoOptions(
    sh: *Shell,
    argv: []const Bytes,
    names: *std.ArrayList(Bytes),
) (Error || error{Usage})!?Bytes {
    assert(argv.len > 0);
    assert(names.items.len == 0);
    var mode: ?Bytes = null;
    var i: u32 = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (eql(arg, "--")) {
            try names.appendSlice(sh.alloc(), argv[i + 1 ..]);
            break;
        }
        if (arg.len < 2 or arg[0] != '-') {
            try names.append(sh.alloc(), arg);
        } else if (std.mem.startsWith(u8, arg, "--mode=")) {
            mode = arg["--mode=".len..];
        } else if (eql(arg, "-m") or eql(arg, "--mode")) {
            i += 1;
            if (i < argv.len) {
                mode = argv[i];
                continue;
            }
            if (arg.len == 2) {
                _ = metadata.usage(sh, "mkfifo", "option requires an argument -- 'm'", .{});
            } else _ = metadata.usage(sh, "mkfifo", "option '--mode' requires an argument", .{});
            return error.Usage;
        } else if (arg[1] == 'm') {
            mode = arg[2..];
        } else {
            if (arg[1] == '-') {
                _ = metadata.usage(sh, "mkfifo", "unrecognized option '{s}'", .{arg});
            } else _ = metadata.usage(sh, "mkfifo", "invalid option -- '{c}'", .{arg[1]});
            return error.Usage;
        }
    }
    return mode;
}

/// `mkfifo [-m MODE] NAME...`: a named pipe the shell's processes share, over an empty file.
/// A symbolic mode starts from `a=rw`, and only a pipe without `-m` takes the umask's bits off.
pub fn mkfifo(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    const k = sh.kernel orelse return 1;
    var names: std.ArrayList(Bytes) = .empty;
    const text = fifoOptions(sh, argv, &names) catch |e| switch (e) {
        error.Usage => return 1,
        else => |failure| return failure,
    };
    if (names.items.len == 0) return metadata.usage(sh, "mkfifo", "missing operand", .{});
    const mode = if (text) |t| metadata.parseMode(t, 0o666, sh.env.umask, false) orelse
        return metadata.fail(sh, "mkfifo", 1, "invalid mode", .{}) else 0o666 & ~sh.env.umask;
    if (mode & ~@as(u32, 0o777) != 0) {
        const why = "mode must specify only file permission bits";
        return metadata.fail(sh, "mkfifo", 1, why, .{});
    }
    var status: u8 = 0;
    for (names.items) |arg| {
        const named = arg.len > 0;
        if (named and (try fifo(sh, arg) != null or sh.exists(sh.alloc(), arg))) {
            sh.report("mkfifo: cannot create fifo '{s}': File exists", .{arg});
            status = 1;
            continue;
        }
        // An empty name is no file, though the volume resolves it to the working directory.
        const made: Error!Bytes = if (named) sh.fileOp(.put, arg, "") else error.NotFound;
        _ = made catch |e| {
            const why = if (e == error.NotFound)
                "No such file or directory"
            else
                "Permission denied";
            sh.report("mkfifo: cannot create fifo '{s}': {s}", .{ arg, why });
            status = 1;
            continue;
        };
        const full = try sh.resolve(sh.alloc(), arg);
        if (sh.tree) |tree| {
            const start = files.mode_fifo | mode;
            const r: files.Request = .{ .op = .chmod, .path = full, .start = start, .whole = true };
            _ = tree.apply(sh.access, r) catch {};
        }
        const pipe = try newPipe(k);
        pipe.path = try sh.gpa.dupe(u8, full);
    }
    assert(status <= 1);
    return status;
}

/// The pipe whose read end `in` is.
fn pipeOf(in: *interp.In) *Pipe {
    assert(in.shared);
    const pipe: *Pipe = @alignCast(@fieldParentPtr("in", in));
    assert(pipe.out.shared);
    return pipe;
}

/// Whether the read end of `pipe` can return: once no other process can write to it, or,
/// for a line, once it holds a newline. A named pipe also waits for its first writer.
fn readable(k: *Kernel, self: *Proc, pipe: *Pipe) bool {
    assert(self.pid >= main_pid);
    assert(pipe.in.shared);
    pipe.in.data = pipe.out.data.items;
    const rest = pipe.in.data[@min(pipe.in.pos, pipe.in.data.len)..];
    if (self.forced) return true;
    if (self.line and std.mem.indexOfScalar(u8, rest, '\n') != null) return true;
    if (self.some and rest.len > 0) return true;
    if (self.past) |left| if (rest.len > left) return true;
    if (written(k, self, pipe)) return false;
    if (pipe.path.len == 0) return true;
    return rest.len > 0 or pipe.opens > pipe.seen;
}

/// Whether a process other than `self` that has not ended writes `pipe`.
fn written(k: *Kernel, self: *Proc, pipe: *Pipe) bool {
    assert(k.procs.items.len > 0);
    assert(pipe.in.shared);
    for (k.procs.items) |p| {
        if (p == self or p.state == .done) continue;
        if (p.sh.writesTo(&pipe.out)) return true;
    }
    return false;
}

/// The commands that read standard input, which wait for a pipe's writers.
const readers = name_map.Map(void, .{
    .{"read"},    .{"mapfile"},   .{"readarray"}, .{"cat"},       .{"head"},  .{"tail"},
    .{"wc"},      .{"sort"},      .{"uniq"},      .{"grep"},      .{"egrep"}, .{"fgrep"},
    .{"sed"},     .{"awk"},       .{"tr"},        .{"cut"},       .{"tee"},   .{"xargs"},
    .{"od"},      .{"base64"},    .{"md5sum"},    .{"paste"},     .{"rev"},   .{"nl"},
    .{"jq"},      .{"bash"},      .{"sh"},        .{"cksum"},     .{"fold"},  .{"sha256sum"},
    .{"sha1sum"}, .{"sha224sum"}, .{"sha384sum"}, .{"sha512sum"}, .{"b2sum"}, .{"shasum"},
    .{"md5"},
});

/// Blocks `sh` before `cmd` runs while its standard input is a pipe a process still writes.
pub fn readBlocks(sh: *Shell, cmd: *const syntax.Command, argv: ?[]const Bytes) bool {
    const k = sh.kernel orelse return false;
    const self = sh.proc.?;
    assert(self.state == .run);
    if (argBlocks(sh, argv)) return true;
    if (cmd.kind != .simple or cmd.kind.simple.len == 0) return false;
    // The expanded name, after any assignments, such as `IFS= read`.
    const first = [_]Bytes{cmd.kind.simple[0].raw};
    const words = argv orelse &first;
    if (words.len == 0) return false;
    const name = words[0];
    if (name.len == 0) return false;
    const in = descriptorRead(sh, name, argv) orelse sh.input() orelse return false;
    if (!in.shared) return false;
    assert(in.pos <= std.math.maxInt(u32));
    const pipe = pipeOf(in);
    // A utility runs to its end in one step, so on a pipeline's pipe each waits for the
    // writers to end, whether or not it reads, and a builtin or function reads as it goes.
    const stage = pipe.out.pipe;
    if (stage and !stageReads(sh, name)) return false;
    if (!stage and !readers.has(name)) return false;
    if (namesFile(sh, name, argv)) return false;
    // These read a pipeline's pipe as it fills (`readWaits`), or wait for its end themselves.
    if (stage and streamers.has(name)) return false;
    self.line = eql(name, "read") and (!stage or lineRead(argv orelse &first));
    self.some = false;
    self.past = null;
    if (readable(k, self, pipe)) {
        self.forced = false;
        pipe.seen = pipe.opens;
        return false;
    }
    self.state = .{ .read = pipe };
    return true;
}

/// The tools that read a pipeline's pipe within their run: each parks on it with
/// `readWaits`, for more bytes or until its writers end.
const streamers = name_map.Map(void, .{
    .{"cat"}, .{"wc"}, .{"head"}, .{"tail"}, .{"grep"}, .{"egrep"}, .{"fgrep"},
});

/// How a command within its run waits on a pipeline's pipe: for a byte, a whole line, or
/// the writers' end.
pub const Wait = enum { some, line, end };

/// Parks `sh` within a command while its standard input is a pipeline's pipe that a process
/// still writes and that holds no byte, no newline or anything at all past what the
/// command read, as `wait` asks. Returns whether it parked. A command that did not park
/// takes what the pipe holds, and the pipe ended when that holds less than `wait` asks.
pub fn readWaits(sh: *Shell, until: Wait) bool {
    return waitInput(sh, until == .line, until == .some, null);
}

/// Parks `sh` on its standard input, a pipeline's pipe, until `readable` holds for the wait
/// that `line`, `some` and `past` name. Returns whether it parked.
fn waitInput(sh: *Shell, line: bool, some: bool, past: ?u32) bool {
    const k = sh.kernel orelse return false;
    const self = sh.proc.?;
    assert(self.state == .run);
    const in = sh.input() orelse return false;
    if (!in.shared or !pipeOf(in).out.pipe) return false;
    self.line = line;
    self.some = some;
    self.past = past;
    if (readable(k, self, pipeOf(in))) {
        self.forced = false;
        return false;
    }
    self.state = .{ .read = pipeOf(in) };
    return true;
}

/// Whether `paths` names standard input as `-`.
pub fn namesStdin(paths: []const Bytes) bool {
    assert(paths.len <= std.math.maxInt(u32));
    for (paths) |path| if (std.mem.eql(u8, path, "-")) return true;
    return false;
}

/// Parks `sh` within a command, as `readWaits` does, until its standard input holds more
/// than the `left` bytes it left unread, or until the pipe's writers end. Returns whether it
/// parked. A writer of a pipe whose reader waits past what it holds goes on (`writable`).
pub fn readWaitsPast(sh: *Shell, left: u32) bool {
    return waitInput(sh, false, false, left);
}

/// Whether standard input holds all it will: no pipeline's pipe, or one whose writers ended.
pub fn inputEnded(sh: *Shell) bool {
    const k = sh.kernel orelse return true;
    const in = sh.input() orelse return true;
    if (!in.shared or !pipeOf(in).out.pipe) return true;
    assert(k.procs.items.len > 0);
    return !written(k, sh.proc.?, pipeOf(in));
}

/// Points the read end `in` of a pipe at the bytes its writers hold, which a write since
/// the last wait may have moved.
pub fn view(in: *interp.In) void {
    assert(in.shared);
    const pipe = pipeOf(in);
    in.data = pipe.out.data.items;
    assert(in.pos <= in.data.len or !pipe.out.pipe);
}

/// Whether descriptor `fd` of `sh` writes a pipeline's pipe, whose reader bounds what it
/// holds.
pub fn writesStage(sh: *Shell, fd: u32) bool {
    const open = sh.env.fds[fd] orelse return false;
    if (open != .out) return false;
    return stagePipe(open.out) != null;
}

/// Whether `name` waits for the writers of a pipeline pipe on its standard input to end: a
/// utility, or `mapfile` and `read`, which waits for a line or for the end.
fn stageReads(sh: *Shell, name: Bytes) bool {
    assert(name.len > 0);
    if (eql(name, "read") or eql(name, "mapfile") or eql(name, "readarray")) return true;
    return !builtins.isBuiltin(name) and !sh.env.functions.contains(name);
}

/// Whether `read` with the words `argv` returns at a newline: no `-d`, `-n` or `-N`, which
/// end it at another delimiter or count.
fn lineRead(argv: []const Bytes) bool {
    assert(argv.len > 0);
    var i: u32 = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (eql(arg, "--") or arg.len < 2 or arg[0] != '-') return true;
        for (arg[1..], 1..) |c, at| {
            if (c == 'd' or c == 'n' or c == 'N') return false;
            // The option's value follows it in this word or in the next.
            if (std.mem.indexOfScalar(u8, "aiptu", c) != null) {
                if (at + 1 == arg.len) i += 1;
                break;
            }
        }
    }
    return true;
}

/// Returns the status of a `read` that a trapped signal ended while it waited, once.
pub fn interrupted(sh: *Shell) ?u8 {
    const p = sh.proc orelse return null;
    assert(p.state == .run);
    if (p.interrupt == 0) return null;
    const sig = p.interrupt;
    p.interrupt = 0;
    assert(sig < 128);
    return 128 + sig;
}

/// Blocks `sh` while an operand names `/dev/fd/N` of a pipe that a process still
/// writes, so the command reads all a process substitution writes.
fn argBlocks(sh: *Shell, argv: ?[]const Bytes) bool {
    const k = sh.kernel.?;
    const self = sh.proc.?;
    assert(self.state == .run);
    const args = argv orelse return false;
    if (args.len < 2) return false;
    for (args[1..]) |arg| {
        if (!std.mem.startsWith(u8, arg, "/dev/fd/")) continue;
        const open = sh.openFd(arg) orelse continue;
        if (open != .in or !open.in.shared) continue;
        const pipe = pipeOf(open.in);
        self.line = false;
        self.some = false;
        self.past = null;
        if (readable(k, self, pipe)) continue;
        self.state = .{ .read = pipe };
        return true;
    }
    assert(self.state == .run);
    return false;
}

/// The descriptor `read -u N` or `mapfile -u N` reads in place of standard input.
fn descriptorRead(sh: *Shell, name: Bytes, argv: ?[]const Bytes) ?*interp.In {
    assert(name.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const args = argv orelse return null;
    if (!eql(name, "read") and !eql(name, "mapfile") and !eql(name, "readarray")) return null;
    var i: u32 = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eql(arg, "--") or arg.len < 2 or arg[0] != '-') return null;
        // Each option letter of the builtin that takes a value, `u` among them.
        const valued = if (eql(name, "read")) "adinNptu" else "dnOsuCc";
        const at = std.mem.indexOfAny(u8, arg[1..], valued) orelse continue;
        const inline_value = at + 2 < arg.len;
        const next = if (i + 1 < args.len) args[i + 1] else "";
        const text = if (inline_value) arg[at + 2 ..] else next;
        if (!inline_value) i += 1;
        if (arg[at + 1] != 'u') continue;
        const fd = std.fmt.parseInt(u32, text, 10) catch return null;
        if (fd >= interp.max_fd) return null;
        const open = sh.env.fds[fd] orelse return null;
        return if (open == .in) open.in else null;
    }
    return null;
}

/// Whether a filter names a file it reads in place of standard input: an operand that
/// exists, other than `-`. read, tr, xargs, tee and the shells always read their input.
fn namesFile(sh: *Shell, name: Bytes, argv: ?[]const Bytes) bool {
    assert(name.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const args = argv orelse return false;
    if (args.len < 2 or always_read.has(name)) return false;
    for (args[1..]) |arg| if (eql(arg, "-")) return false;
    for (args[1..]) |arg| {
        if (arg.len == 0 or arg[0] == '-') continue;
        if (std.mem.startsWith(u8, arg, "/proc/") or sh.exists(sh.alloc(), arg)) return true;
    }
    return false;
}

/// The readers that read standard input whatever their operands.
const always_read = std.StaticStringMap(void).initComptime(.{
    .{"read"}, .{"mapfile"}, .{"readarray"}, .{"tr"}, .{"xargs"}, .{"tee"}, .{"bash"}, .{"sh"},
});

fn nextJob(k: *Kernel, ppid: u32) u32 {
    assert(k.procs.items.len <= max_procs);
    var top: u32 = 0;
    for (k.procs.items) |p| {
        if (p.ppid == ppid and !p.gone and p.pid != main_pid) top = @max(top, p.job);
    }
    assert(top < max_procs + 1);
    return top + 1;
}

/// Runs every process until each ends or none can go on, or until the kernel's slice of
/// steps runs out or a command waits for the host. Returns false then. Errors of the main
/// process and bounds that any process meets return.
pub fn schedule(sh: *Shell) Error!bool {
    const k = sh.kernel.?;
    var current: *Proc = sh.proc.?;
    assert(current.pid == main_pid);
    // The host answers the call it was asked, so its process goes first.
    var asked = k.asking();
    if (asked) |p| p.state = .run;
    for (0..std.math.maxInt(u32)) |_| {
        refresh(k);
        const next = asked orelse pick(k, current);
        asked = null;
        const p = next orelse {
            if (wakeEarliest(k) or forceRead(k)) continue;
            return true;
        };
        current = p;
        p.sh.run() catch |e| {
            // A bound met in any process ends the run, as one the main process meets does.
            if (p.pid == main_pid) return e;
            if (e == error.Limit or e == error.OutOfMemory) {
                // The main process reports it at the line the process reached.
                sh.line = p.sh.line;
                return e;
            }
            p.sh.report("internal error", .{});
            p.sh.abort();
            p.sh.status = 2;
        };
        if (sh.host) |host| if (host.stopped) |stop| if (stop.*) {
            // A substitution releases its pending jobs while the kernel still owns them.
            sh.abort();
            return true;
        };
        if (p.state == .host) return false;
        if (p.sh.frames.items.len == p.sh.base) finish(k, p);
        if (k.steps) |left| if (left == 0) return false;
    }
    assert(k.procs.items.len > 0);
    return true;
}

fn pick(k: *Kernel, current: *Proc) ?*Proc {
    assert(k.procs.items.len > 0);
    assert(k.procs.items[0].pid == main_pid);
    if (comptime sim) if (pickDrawn(k)) |p| return p;
    // A wait that reaped `current` freed it, so it is read only while the list holds it.
    for (k.procs.items) |p| {
        if (p == current and p.state == .run) return p;
    }
    for (k.procs.items) |p| {
        if (p.state == .run) return p;
    }
    return null;
}

/// The runnable process a simulation's schedule draws, as any order of ready processes is
/// one a machine may run. Null keeps the fixed order.
fn pickDrawn(k: *Kernel) ?*Proc {
    assert(k.procs.items.len > 0);
    var ready_count: u32 = 0;
    for (k.procs.items) |p| ready_count += @intFromBool(p.state == .run);
    if (ready_count == 0) return null;
    var n = @import("root").shell_schedule.pick(ready_count) orelse return null;
    assert(n < ready_count);
    for (k.procs.items) |p| {
        if (p.state != .run) continue;
        if (n == 0) return p;
        n -= 1;
    }
    unreachable;
}

fn wakeEarliest(k: *Kernel) bool {
    assert(k.procs.items.len > 0);
    var first: ?*Proc = null;
    for (k.procs.items) |p| {
        if (p.state != .sleep) continue;
        if (first == null or p.state.sleep < first.?.state.sleep) first = p;
    }
    const p = first orelse return false;
    p.sh.now = @max(p.sh.now, p.state.sleep);
    p.state = .run;
    assert(p.state == .run);
    return true;
}

/// Wakes the first process blocked on a pipe when every process blocks, so its read
/// takes what the pipe holds, as a reader that a writer waits for would.
fn forceRead(k: *Kernel) bool {
    assert(k.procs.items.len > 0);
    assert(k.procs.items.len <= max_procs);
    for (k.procs.items) |p| {
        if (p.state != .read) continue;
        p.forced = true;
        p.state = .run;
        return true;
    }
    return false;
}

/// Whether the process `pid` ended or no longer exists.
fn joined(k: *Kernel, pid: u32) bool {
    const p = find(k, pid) orelse return true;
    return p.state == .done;
}

fn finish(k: *Kernel, p: *Proc) void {
    assert(p.sh.frames.items.len == p.sh.base);
    p.sh.abort();
    assert(p.state != .done);
    if (p.closes) |pipe| pipe.out.closed = true;
    p.status = p.sh.status;
    p.end_ns = p.sh.now;
    p.sig = p.sh.signal_end;
    k.ended(p);
    if (p.pid != main_pid) p.sh.release();
    p.state = .done;
    if (p.foreground) return;
    for (k.procs.items) |q| {
        if (q.state == .done or q.sh.env.pid != p.ppid) continue;
        q.sh.childEnded();
        // POSIX mode lets a trapped SIGCHLD end `wait`, with 128 plus the signal.
        const trapped = q.sh.env.traps[17] != null;
        if (q.state == .wait and trapped and q.sh.env.options.posix) {
            q.targets.clearRetainingCapacity();
            q.sh.status = 128 + 17;
            q.state = .run;
        }
    }
}

/// Wakes the processes whose `wait` can return and whose substitutions no job holds.
fn refresh(k: *Kernel) void {
    assert(k.procs.items.len > 0);
    for (k.procs.items) |p| {
        if (p.state == .hold and !held(k, p, p.state.hold)) p.state = .run;
        if (p.state == .read and readable(k, p, p.state.read)) p.state = .run;
        if (p.state == .write and writable(k, p, p.state.write)) p.state = .run;
    }
    // A stage that went on above keeps its starter waiting.
    for (k.procs.items) |p| {
        if (p.state == .feed and !feeding(k, p, p.state.feed)) p.state = .run;
        if (p.state == .join and joined(k, p.state.join)) p.state = .run;
    }
    // A wait that returns reaps children, which changes the list, so each pass completes one.
    outer: for (0..max_procs) |_| {
        for (k.procs.items) |p| {
            if (p.state != .wait) continue;
            const found = ready(k, p) orelse continue;
            complete(k, p, found);
            continue :outer;
        }
        break;
    }
    assert(k.procs.items.len > 0);
}

const Found = struct { status: u8, pid: ?u32, end_ns: i64 };

/// Returns what `p`'s wait returns once it can, or null while it waits.
fn ready(k: *Kernel, p: *Proc) ?Found {
    assert(p.pid >= main_pid);
    assert(k.procs.items.len > 0);
    var out: Found = .{ .status = 0, .pid = null, .end_ns = p.sh.now };
    if (p.targets.items.len == 0) {
        for (k.procs.items) |c| {
            if (c.ppid != p.sh.env.pid or c.gone or c == p or c.pid == main_pid) continue;
            // A `wait` for every child passes over a stopped one, as bash warns of it.
            if (c.state == .stopped) continue;
            if (c.state != .done) {
                if (!p.any) return null;
                continue;
            }
            out.end_ns = @max(out.end_ns, c.end_ns);
            if (p.any) return .{ .status = c.status, .pid = c.pid, .end_ns = c.end_ns };
        }
        return if (p.any) null else out;
    }
    for (p.targets.items) |pid| {
        const c = find(k, pid) orelse continue;
        // Under job control a `wait` for a job returns when it stops, with 128 plus the signal.
        if (c.state == .stopped and p.sh.env.options.monitor) {
            return .{ .status = 128 + c.state.stopped, .pid = null, .end_ns = p.sh.now };
        }
        if (c.state != .done) {
            if (!p.any) return null;
            continue;
        }
        if (p.any) return .{ .status = c.status, .pid = c.pid, .end_ns = c.end_ns };
        out = .{ .status = c.status, .pid = c.pid, .end_ns = @max(out.end_ns, c.end_ns) };
    }
    return if (p.any) null else out;
}

fn complete(k: *Kernel, p: *Proc, found: Found) void {
    assert(p.state == .wait);
    assert(p.sh.env.pid >= main_pid);
    p.sh.now = @max(p.sh.now, found.end_ns);
    p.sh.status = found.status;
    if (p.fg_int and found.status == 128 + 2) {
        p.sh.signal = 2;
        p.sig = 2;
    }
    p.fg_wait = false;
    p.fg_int = false;
    // `wait` ran as a simple command, whose status PIPESTATUS holds once it returns.
    p.sh.pipestatus.clearRetainingCapacity();
    p.sh.pipestatus.append(p.sh.gpa, found.status) catch {};
    p.state = .run;
    if (found.pid) |pid| {
        if (p.report) |name| setPid(p.sh, name, pid);
        if (p.any or p.targets.items.len > 0) reapPid(k, pid);
    }
    if (!p.any and p.targets.items.len == 0) reapChildren(k, p.sh.env.pid);
    for (p.targets.items) |pid| reapPid(k, pid);
    p.targets.clearRetainingCapacity();
}

fn setPid(sh: *Shell, name: Bytes, pid: u32) void {
    assert(name.len > 0);
    assert(pid >= main_pid);
    const text = sh.alloc().print("{d}", .{pid}) catch return;
    sh.setVar(name, .{ .value = text }) catch {};
}

fn find(k: *Kernel, pid: u32) ?*Proc {
    assert(k.procs.items.len <= max_procs);
    assert(pid <= std.math.maxInt(u32));
    for (k.procs.items) |p| {
        if (p.pid == pid) return p;
    }
    return null;
}

/// Removes a finished child, whose status a `wait` returned.
fn reapPid(k: *Kernel, pid: u32) void {
    assert(pid != main_pid);
    assert(k.procs.items.len > 0);
    for (k.procs.items, 0..) |p, i| {
        if (p.pid != pid or p.state != .done) continue;
        unbindCoproc(k, p);
        _ = k.procs.orderedRemove(i);
        free(k, p);
        return;
    }
}

/// Unsets a reaped coprocess's `NAME` and `NAME_PID` in the shell that started it, while they
/// still name it, as bash's coproc_reap does.
fn unbindCoproc(k: *Kernel, p: *Proc) void {
    assert(p.state == .done);
    assert(p.coproc_len <= max_coproc_name);
    if (p.coproc_len == 0) return;
    const parent = find(k, p.ppid) orelse return;
    const sh = parent.sh;
    const name = p.coproc_name[0..p.coproc_len];
    const pid_name = sh.alloc().print("{s}_PID", .{name}) catch return;
    const text = sh.alloc().print("{d}", .{p.pid}) catch return;
    const v = sh.env.vars.get(pid_name) orelse return;
    if (v.value != .scalar or !eql(v.value.scalar, text)) return;
    sh.env.vars.remove(pid_name);
    sh.env.vars.remove(name);
}

fn reapChildren(k: *Kernel, ppid: u32) void {
    assert(k.procs.items.len > 0);
    var i: u32 = 0;
    while (i < k.procs.items.len) {
        const p = k.procs.items[i];
        if (p.ppid == ppid and p.state == .done and p.pid != main_pid) {
            unbindCoproc(k, p);
            _ = k.procs.orderedRemove(i);
            free(k, p);
        } else i += 1;
    }
    assert(i == k.procs.items.len);
}

/// Whether a process other than `self` writes to `out`, which a substitution then waits for.
fn held(k: *Kernel, self: *Proc, out: *interp.Out) bool {
    assert(k.procs.items.len > 0);
    assert(self.pid >= main_pid);
    for (k.procs.items) |p| {
        if (p == self or p.state == .done) continue;
        if (p.sh.writesTo(out)) return true;
    }
    return false;
}

/// Blocks `sh` while a job writes to `out`. Returns whether it blocked.
pub fn hold(sh: *Shell, out: *interp.Out) bool {
    const k = sh.kernel orelse return false;
    const self = sh.proc.?;
    assert(self.state == .run);
    if (!held(k, self, out)) return false;
    self.state = .{ .hold = out };
    assert(self.state == .hold);
    return true;
}

/// Lets other processes run once `sh` took a quantum of steps without blocking, as a
/// process that computes shares the processor. The quantum counts as virtual time.
pub fn preempt(sh: *Shell) void {
    const p = sh.proc orelse return;
    if (p.state != .run) return;
    assert(p.steps < quantum);
    p.steps += 1;
    if (comptime sim) {
        // A drawn quantum counts as virtual time in proportion to the steps it took.
        const limit: u32 = @import("root").shell_schedule.quantum();
        assert(limit > 0);
        assert(limit <= quantum);
        if (p.steps < limit) return;
        const used = p.steps;
        p.steps = 0;
        if (!others(sh.kernel.?, p)) return;
        sh.now +|= @divTrunc(quantum_ns * used, quantum);
        p.state = .{ .sleep = sh.now };
        return;
    }
    if (p.steps < quantum) return;
    p.steps = 0;
    if (!others(sh.kernel.?, p)) return;
    sh.now +|= quantum_ns;
    p.state = .{ .sleep = sh.now };
    assert(p.steps == 0);
}

/// Blocks `sh` in `sleep` until its clock's time, when another process can run meanwhile.
pub fn sleep(sh: *Shell) void {
    const k = sh.kernel orelse return;
    const self = sh.proc.?;
    assert(self.state == .run);
    self.steps = 0;
    if (!others(k, self)) return;
    self.state = .{ .sleep = sh.now };
    assert(self.state == .sleep);
}

/// Returns the signal a pid's subshell left for it, once the pid runs again. A shell that
/// `waited` for a child ignores SIGINT, where one that read a command substitution's pipe
/// takes it, as bash blocks in read there.
pub fn takePending(sh: *Shell, waited: bool) void {
    const k = sh.kernel orelse return;
    assert(k.pending.items.len <= max_pending);
    assert(sh.env.pid >= main_pid);
    for (k.pending.items, 0..) |p, i| {
        if (p.pid != sh.env.pid) continue;
        _ = k.pending.orderedRemove(i);
        // A shell that waited for a program ignores SIGINT unless the program died of it.
        const int = waited and p.sig == 2 and sh.env.traps[2] == null and sh.status != 130;
        if (sh.signal == 0 and !int) sh.signal = p.sig;
        return;
    }
}

/// Whether the shell's state never has a signal waiting.
pub fn quiet(sh: *const Shell) bool {
    const k = sh.kernel orelse return true;
    assert(k.pending.items.len <= max_pending);
    assert(k.procs.items.len > 0);
    return k.pending.items.len == 0;
}

/// Sends `sig` to `pid`. Returns false when no process has the pid.
pub fn send(sh: *Shell, pid: u32, sig: u32) Error!bool {
    assert(sig < interp.trap_count);
    assert(sh.env.pid >= main_pid);
    if (pid == sh.env.pid) {
        if (sig != 0) sh.signal = sig;
        return true;
    }
    const k = sh.kernel orelse return false;
    for (k.procs.items) |p| {
        if (p.state == .done or p == sh.proc.? or p.sh.env.pid != pid) continue;
        signalAt(p, sig, sh.now);
        return true;
    }
    for (k.procs.items) |p| {
        if (p.state == .done or !p.sh.holdsPid(pid)) continue;
        if (sig == 0) return true;
        if (k.pending.items.len >= max_pending) return true;
        for (k.pending.items) |q| if (q.pid == pid and q.sig == sig) return true;
        try k.pending.append(k.gpa, .{ .pid = pid, .sig = sig });
        return true;
    }
    for (k.procs.items) |p| {
        if (p.pid == pid and !p.gone) return true;
    }
    return false;
}

/// Whether `sig` stops a process that does not trap it: SIGSTOP, SIGTSTP, SIGTTIN, SIGTTOU.
fn stops(sig: u32) bool {
    assert(sig < interp.trap_count);
    assert(interp.trap_count > 22);
    return sig >= 19 and sig <= 22;
}

/// Stops the job that sent itself a stop signal, as the kernel stops a process. Returns
/// false for the main shell, which runs on.
pub fn stopSelf(sh: *Shell, sig: u32) bool {
    assert(sig < interp.trap_count);
    assert(sh.frames.items.len <= interp.max_frames);
    if (!stops(sig)) return false;
    const p = sh.proc orelse return false;
    if (p.pid == main_pid) return false;
    p.before = .run;
    p.state = .{ .stopped = @intCast(sig) };
    return true;
}

/// Sends `sig` to every process, as a signal to the shell's process group reaches them.
pub fn sendGroup(sh: *Shell, sig: u32) Error!void {
    const k = sh.kernel orelse return sh.setSignal(sig);
    assert(sig < interp.trap_count);
    assert(k.procs.items.len > 0);
    for (k.procs.items) |p| {
        if (p.state == .done or p == sh.proc.?) continue;
        signalAt(p, sig, sh.now);
    }
    // A subshell's process holds each shell it runs in, whose pid takes the signal when the
    // subshell returns to it. A stop or SIGCONT already reaches the whole process.
    const whole = stops(sig) or sig == 18;
    if (sig != 0 and !whole) for (sh.frames.items) |*f| {
        if (f.kind == .pipeline) f.kind.pipeline.group_sig = sig;
        const saved = switch (f.kind) {
            .subshell => |*x| x.saved,
            .capture => |*x| x.saved,
            else => continue,
        };
        try queueGroup(k, saved.pid, sh.env.pid, sig);
    };
    sh.setSignal(sig);
}

/// Queues `sig` for the shell `pid` a subshell runs in, once, unless `pid` is the subshell's.
fn queueGroup(k: *Kernel, pid: u32, current: u32, sig: u32) Error!void {
    assert(sig != 0);
    assert(pid >= main_pid);
    if (pid == current or k.pending.items.len >= max_pending) return;
    for (k.pending.items) |q| if (q.pid == pid and q.sig == sig) return;
    try k.pending.append(k.gpa, .{ .pid = pid, .sig = sig });
}

/// Delivers `sig` at the sender's time `now`. A sleep the signal cuts short ends then, not
/// at the time the sleep would have woken.
fn signalAt(p: *Proc, sig: u32, now: i64) void {
    assert(p.state != .done);
    assert(sig < interp.trap_count);
    const slept = p.state == .sleep;
    deliver(p, sig);
    if (slept and p.state == .run) p.sh.now = @min(p.sh.now, now);
}

/// Hands a signal to another process: its trap runs when it next runs, a trapped signal
/// interrupts its `wait`, and an untrapped one ends it.
fn deliver(p: *Proc, sig: u32) void {
    assert(p.state != .done);
    assert(sig < interp.trap_count);
    // SIGCONT continues a stopped process even when it ignores or traps the signal.
    if (sig == 18 and p.state == .stopped) p.state = p.before;
    if (sig == 0 or p.sh.ignores(sig)) return;
    const catchable = sig != 9 and sig != 19;
    const trap = if (catchable) p.sh.env.traps[sig] else null;
    if (trap) |t| if (t.len == 0) return;
    if (trap == null and stops(sig)) {
        // The main shell, which a case's harness waits for, never stops.
        if (p.state == .stopped or p.pid == main_pid) return;
        p.before = p.state;
        p.state = .{ .stopped = @intCast(sig) };
        return;
    }
    if (trap == null and Shell.ignoredByDefault(sig)) return;
    if (trap == null and catchable and p.sh.asyncIgnores(sig)) return;
    // bash's wait_for ends the shell on SIGINT only when the foreground job died of it.
    if (trap == null and sig == 2 and p.state == .wait and p.fg_wait) {
        p.fg_int = true;
        return;
    }
    p.sh.signal = sig;
    if (trap == null) {
        p.sig = sig;
        p.state = .run;
        return;
    }
    // In POSIX mode a trapped signal ends a `read` that waits for its line.
    if (p.state == .read and p.line and p.sh.env.options.posix) {
        p.interrupt = @intCast(sig);
        p.state = .run;
    }
    if (p.state == .wait and !p.fg_wait) {
        p.targets.clearRetainingCapacity();
        p.sh.status = @intCast(128 + sig);
        p.state = .run;
    }
}

fn report(sh: *Shell, name: Bytes, comptime fmt: []const u8, args: anytype) void {
    assert(name.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const message = sh.alloc().print(fmt, args) catch return;
    sh.report("{s}: {s}", .{ name, message });
}

/// The jobs `sh` lists: its children and, in a subshell, its parent shell's.
fn children(sh: *Shell, out: *std.ArrayList(*Proc)) Error!void {
    const k = sh.kernel orelse return;
    assert(k.procs.items.len <= max_procs);
    assert(out.items.len == 0);
    for (k.procs.items) |p| {
        if (p.gone or p.psub or p.pid == main_pid) continue;
        if (p.ppid == sh.env.pid or p.ppid == sh.env.owner) try out.append(sh.alloc(), p);
    }
    std.mem.sort(*Proc, out.items, {}, byJob);
}

fn byJob(_: void, a: *Proc, b: *Proc) bool {
    assert(b.pid >= main_pid);
    assert(a.pid >= main_pid);
    return a.job < b.job;
}

/// The number of jobs `sh` lists, which `\j` in a prompt shows.
pub fn count(sh: *Shell) u32 {
    const k = sh.kernel orelse return 0;
    assert(k.procs.items.len <= max_procs);
    var n: u32 = 0;
    for (k.procs.items) |p| {
        if (p.gone or p.psub or p.pid == main_pid) continue;
        if (p.ppid == sh.env.pid or p.ppid == sh.env.owner) n += 1;
    }
    assert(n < max_procs);
    return n;
}

/// Finds the job a job spec names: `%N`, `%%`, `%+`, `%-`, `%NAME` or `%?TEXT`.
fn jobSpec(sh: *Shell, spec: Bytes) Error!?*Proc {
    assert(spec.len > 0);
    assert(spec[0] == '%');
    var list: std.ArrayList(*Proc) = .empty;
    try children(sh, &list);
    const table = list.items;
    const rest = spec[1..];
    if (rest.len == 0 or eql(rest, "%") or eql(rest, "+")) {
        return if (table.len > 0) table[table.len - 1] else null;
    }
    if (eql(rest, "-")) return if (table.len > 1) table[table.len - 2] else null;
    if (std.fmt.parseInt(u32, rest, 10)) |n| {
        for (table) |p| if (p.job == n) return p;
        return null;
    } else |_| {}
    var i: u32 = @intCast(table.len);
    while (i > 0) {
        i -= 1;
        const p = table[i];
        const hit = if (rest[0] == '?')
            std.mem.indexOf(u8, p.text, rest[1..]) != null
        else
            std.mem.startsWith(u8, p.text, rest);
        if (hit) return p;
    }
    return null;
}

fn eql(a: Bytes, b: Bytes) bool {
    assert(a.len <= std.math.maxInt(u32));
    assert(b.len <= std.math.maxInt(u32));
    return std.mem.eql(u8, a, b);
}

/// The pid an operand of `wait` or `kill` names, or null after reporting why not.
fn target(sh: *Shell, name: Bytes, arg: Bytes) Error!?u32 {
    assert(name.len > 0);
    if (arg.len > 0 and arg[0] == '%') {
        const p = try jobSpec(sh, arg) orelse {
            report(sh, name, "{s}: no such job", .{arg});
            return null;
        };
        return p.pid;
    }
    const pid = std.fmt.parseInt(u32, arg, 10) catch {
        if (eql(name, "wait")) {
            report(sh, name, "`{s}': not a pid or valid job spec", .{arg});
        } else report(sh, name, "{s}: arguments must be process or job IDs", .{arg});
        return null;
    };
    assert(pid <= std.math.maxInt(u32));
    return pid;
}

const WaitOptions = struct { any: bool = false, report: ?Bytes = null, rest: []const Bytes };

fn waitOptions(sh: *Shell, argv: []const Bytes) ?WaitOptions {
    assert(argv.len > 0);
    var o: WaitOptions = .{ .rest = argv[1..] };
    while (o.rest.len > 0 and o.rest[0].len > 1 and o.rest[0][0] == '-') {
        const arg = o.rest[0];
        o.rest = o.rest[1..];
        if (eql(arg, "--")) break;
        for (arg[1..], 1..) |c, i| switch (c) {
            'n' => o.any = true,
            'f' => {},
            'p' => {
                if (i + 1 < arg.len) {
                    o.report = arg[i + 1 ..];
                } else if (o.rest.len > 0) {
                    o.report = o.rest[0];
                    o.rest = o.rest[1..];
                } else {
                    report(sh, "wait", "-p: option requires an argument", .{});
                    return null;
                }
                break;
            },
            else => {
                report(sh, "wait", "-{c}: invalid option", .{c});
                sh.usage("wait: usage: wait [-fn] [-p var] [id ...]", .{});
                return null;
            },
        };
    }
    assert(o.rest.len < argv.len);
    return o;
}

/// The `wait` builtin. Its status comes later when it blocks, as the scheduler sets it.
pub fn wait(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(index < sh.frames.items.len);
    assert(argv.len > 0);
    const o = waitOptions(sh, argv) orelse return 2;
    if (o.report) |name| if (!builtins.validTarget(name)) {
        report(sh, "wait", "`{s}': not a valid identifier", .{name});
        return 1;
    };
    const self = sh.proc orelse return 0;
    const k = sh.kernel.?;
    self.targets.clearRetainingCapacity();
    self.any = o.any;
    if (self.report) |r| sh.gpa.free(r);
    self.report = if (o.report) |r| try sh.gpa.dupe(u8, r) else null;
    var status: u8 = 0;
    for (o.rest) |arg| {
        const pid = try target(sh, "wait", arg) orelse {
            status = if (arg.len > 0 and arg[0] == '%') 127 else 1;
            continue;
        };
        const c = find(k, pid);
        if (c == null or c.?.ppid != sh.env.pid or c.?.gone) {
            if (savedStatus(k, sh.env.pid, pid)) |st| {
                if (o.any) return st;
                status = st;
                continue;
            }
            report(sh, "wait", "pid {d} is not a child of this shell", .{pid});
            status = 127;
            continue;
        }
        if (c.?.state == .stopped and sh.env.options.monitor) {
            sh.report("warning: wait_for_job: job {d} is stopped", .{c.?.job});
        }
        if (o.any and c.?.state == .done) {
            const st = c.?.status;
            if (self.report) |name| setPid(sh, name, pid);
            reapPid(k, pid);
            return st;
        }
        try self.targets.append(sh.gpa, pid);
        status = 0;
    }
    if (o.rest.len > 0 and self.targets.items.len == 0) return status;
    if (o.any and o.rest.len == 0 and !hasChildren(k, sh.env.pid)) return 127;
    self.state = .wait;
    if (ready(k, self)) |found| {
        complete(k, self, found);
        return if (status != 0 and !o.any) status else found.status;
    }
    return 0;
}

fn savedStatus(k: *Kernel, ppid: u32, pid: u32) ?u8 {
    assert(k.saved.items.len <= max_procs);
    assert(ppid > 0);
    for (k.saved.items) |q| {
        if (q.pid == pid and q.ppid == ppid) return q.status;
    }
    return null;
}

fn hasChildren(k: *Kernel, ppid: u32) bool {
    assert(k.procs.items.len <= max_procs);
    assert(ppid >= main_pid);
    for (k.procs.items) |p| {
        if (p.ppid == ppid and !p.gone and p.pid != main_pid) return true;
    }
    return false;
}

/// The state `jobs` prints for a job, padded as bash pads it.
fn stateText(a: Allocator, p: *Proc) Error!Bytes {
    assert(p.pid > main_pid);
    assert(p.job > 0);
    if (p.state == .stopped) return switch (p.state.stopped) {
        19 => "Stopped (signal)",
        21 => "Stopped (tty input)",
        22 => "Stopped (tty output)",
        else => "Stopped",
    };
    if (p.state != .done) return "Running";
    if (p.sig != 0) return switch (p.sig) {
        1 => "Hangup",
        2 => "Interrupt",
        9 => "Killed",
        10 => "User defined signal 1",
        12 => "User defined signal 2",
        13 => "Broken pipe",
        15 => "Terminated",
        else => try a.print("Signal {d}", .{p.sig}),
    };
    if (p.status == 0) return "Done";
    return try a.print("Exit {d}", .{p.status});
}

/// The `jobs` builtin: one line per job, and finished jobs leave the table once listed.
pub fn jobs(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(index < sh.frames.items.len);
    assert(argv.len > 0);
    var pids = false;
    var long = false;
    var running = false;
    var stopped = false;
    for (argv[1..]) |arg| {
        if (arg.len < 2 or arg[0] != '-') continue;
        for (arg[1..]) |c| switch (c) {
            'p' => pids = true,
            'l' => long = true,
            'r' => running = true,
            's' => stopped = true,
            'n' => {},
            else => {
                report(sh, "jobs", "-{c}: invalid option", .{c});
                sh.usage(
                    "jobs: usage: jobs [-lnprs] [jobspec ...] or jobs -x command [args]",
                    .{},
                );
                return 2;
            },
        };
    }
    var list: std.ArrayList(*Proc) = .empty;
    try children(sh, &list);
    var shown = list;
    const status = try namedJobs(sh, argv, &shown);
    const a = sh.alloc();
    for (shown.items) |p| {
        if (stopped and p.state != .stopped) continue;
        if (running and (p.state == .done or p.state == .stopped)) continue;
        const i = std.mem.findScalar(*Proc, list.items, p).?;
        if (pids) {
            try sh.print(1, "{d}\n", .{p.pid});
            continue;
        }
        const mark: u8 = switch (list.items.len - i) {
            1 => '+',
            2 => '-',
            else => ' ',
        };
        const pid = if (long) try a.print(" {d}", .{p.pid}) else " ";
        const tail = if (p.state == .done or p.state == .stopped) "" else " &";
        const state = try stateText(a, p);
        try sh.print(1, "[{d}]{c}{s} {s: <24}{s}{s}\n", .{ p.job, mark, pid, state, p.text, tail });
    }
    for (shown.items) |p| {
        if (p.state == .done and !pids) p.gone = true;
    }
    return status;
}

/// Keeps the jobs that `jobs` names after its options, if it names any. Returns 1 when one
/// names no job, as bash's jobs.def reports it.
fn namedJobs(sh: *Shell, argv: []const Bytes, list: *std.ArrayList(*Proc)) Error!u8 {
    assert(argv.len > 0);
    assert(list.items.len <= max_procs);
    var keep: std.ArrayList(*Proc) = .empty;
    var status: u8 = 0;
    var any = false;
    for (argv[1..]) |arg| {
        if (arg.len > 1 and arg[0] == '-' and !any) continue;
        any = true;
        const found: ?*Proc = if (arg.len > 0 and arg[0] == '%') try jobSpec(sh, arg) else blk: {
            const pid = std.fmt.parseInt(u32, arg, 10) catch break :blk null;
            for (list.items) |p| if (p.pid == pid) break :blk p;
            break :blk null;
        };
        const p = found orelse {
            report(sh, "jobs", "{s}: no such job", .{arg});
            status = 1;
            continue;
        };
        try keep.append(sh.alloc(), p);
    }
    if (any) list.* = keep;
    assert(status <= 1);
    return status;
}

/// The `disown` builtin: the jobs leave the table and run on.
pub fn disown(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(index < sh.frames.items.len);
    assert(argv.len > 0);
    var list: std.ArrayList(*Proc) = .empty;
    try children(sh, &list);
    var all = false;
    var status: u8 = 0;
    var named = false;
    for (argv[1..]) |arg| {
        if (arg.len > 1 and arg[0] == '-' and !named) {
            for (arg[1..]) |c| switch (c) {
                'a' => all = true,
                'h', 'r' => {},
                else => {
                    report(sh, "disown", "-{c}: invalid option", .{c});
                    sh.usage("disown: usage: disown [-h] [-ar] [jobspec ... | pid ...]", .{});
                    return 2;
                },
            };
            continue;
        }
        named = true;
        const pid = try target(sh, "disown", arg) orelse {
            status = 1;
            continue;
        };
        for (list.items) |p| {
            if (p.pid == pid) p.gone = true;
        }
    }
    if (all) {
        for (list.items) |p| p.gone = true;
    } else if (!named) {
        if (list.items.len == 0) {
            report(sh, "disown", "current: no such job", .{});
            return 1;
        }
        list.items[list.items.len - 1].gone = true;
    }
    return status;
}

/// The `fg` and `bg` builtins. Without job control they fail as bash's do.
pub fn foreground(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(index < sh.frames.items.len);
    assert(argv.len > 0);
    const name = argv[0];
    if (!sh.env.options.monitor) {
        report(sh, name, "no job control", .{});
        return 1;
    }
    const spec = if (argv.len > 1) argv[1] else "%+";
    const p = (if (spec[0] == '%') try jobSpec(sh, spec) else null) orelse {
        const shown = if (argv.len > 1) spec else "current";
        report(sh, name, "{s}: no such job", .{shown});
        return 1;
    };
    const was_stopped = p.state == .stopped;
    if (p.state != .done) deliver(p, 18);
    if (eql(name, "bg")) {
        if (was_stopped) try sh.print(1, "[{d}]+ {s} &\n", .{ p.job, p.text });
        if (!was_stopped and p.state != .done) {
            report(sh, name, "job {d} already in background", .{p.job});
        }
        return 0;
    }
    try sh.print(1, "{s}\n", .{p.text});
    const self = sh.proc.?;
    self.targets.clearRetainingCapacity();
    try self.targets.append(sh.gpa, p.pid);
    self.any = false;
    self.state = .wait;
    if (ready(sh.kernel.?, self)) |found| {
        complete(sh.kernel.?, self, found);
        return found.status;
    }
    return 0;
}

/// Sends `sig` to the job or pid `arg` names, as `kill` does. Returns false on failure.
pub fn kill(sh: *Shell, arg: Bytes, sig: u32) Error!bool {
    assert(arg.len > 0);
    assert(sig < interp.trap_count);
    if (eql(arg, "0") or eql(arg, "-0")) {
        try sendGroup(sh, sig);
        return true;
    }
    if (arg[0] == '-') {
        const group = std.fmt.parseInt(u32, arg[1..], 10) catch {
            report(sh, "kill", "{s}: arguments must be process or job IDs", .{arg});
            return false;
        };
        if (group == main_pid) {
            try sendGroup(sh, sig);
            return true;
        }
        if (try send(sh, group, sig)) return true;
        report(sh, "kill", "({s}) - No such process", .{arg});
        return false;
    }
    const pid = try target(sh, "kill", arg) orelse return false;
    if (try send(sh, pid, sig)) {
        // bash's kill_pid continues a stopped job after SIGTERM or SIGHUP, so it acts on it.
        const k = sh.kernel orelse return true;
        const p = find(k, pid) orelse return true;
        if (arg[0] == '%' and (sig == 1 or sig == 15) and p.state == .stopped) deliver(p, 18);
        return true;
    }
    report(sh, "kill", "({d}) - No such process", .{pid});
    return false;
}

/// The pids of the processes alive now: each process's own and those its subshells wait in.
fn alive(sh: *Shell, out: *std.ArrayList(u32)) Error!void {
    const k = sh.kernel orelse return;
    assert(out.items.len == 0);
    for (k.procs.items) |p| {
        if (p.state == .done) continue;
        for (p.sh.frames.items) |*f| {
            const saved = switch (f.kind) {
                .subshell => |*x| x.saved,
                .capture => |*x| x.saved,
                else => continue,
            };
            try out.append(sh.alloc(), saved.pid);
        }
        try out.append(sh.alloc(), p.sh.env.pid);
    }
    assert(out.items.len >= 1);
}

const ps_fields = std.StaticStringMap(Bytes).initComptime(.{
    .{ "pid", "PID" },      .{ "ppid", "PPID" }, .{ "pgid", "PGID" }, .{ "comm", "COMMAND" },
    .{ "args", "COMMAND" }, .{ "cmd", "CMD" },   .{ "stat", "STAT" }, .{ "tty", "TT" },
    .{ "user", "USER" },    .{ "time", "TIME" },
});

/// The `ps` utility over the shell's own processes: `-p`, `-o` and `-e`.
pub fn ps(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    var cols: std.ArrayList(Bytes) = .empty;
    var only: std.ArrayList(u32) = .empty;
    var picked = false;
    var i: u32 = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        const takes = eql(arg, "-o") or eql(arg, "-p");
        const value = if (takes and i + 1 < argv.len) argv[i + 1] else "";
        if (takes) i += 1;
        if (eql(arg, "-o")) {
            var it = std.mem.splitAny(u8, value, ", ");
            while (it.next()) |c| if (c.len > 0) try cols.append(a, c);
        } else if (eql(arg, "-p")) {
            picked = true;
            var it = std.mem.splitAny(u8, value, ", ");
            while (it.next()) |c| try only.append(a, std.fmt.parseInt(u32, c, 10) catch 0);
        } else if (arg.len > 0 and arg[0] != '-') {
            picked = true;
            try only.append(a, std.fmt.parseInt(u32, arg, 10) catch 0);
        }
    }
    var live: std.ArrayList(u32) = .empty;
    try alive(sh, &live);
    std.mem.sort(u32, live.items, {}, std.sort.asc(u32));
    if (cols.items.len == 0) {
        // The columns procps prints by default, in its widths.
        try sh.write(1, "    PID TTY          TIME CMD\n");
        var shown = false;
        for (live.items) |pid| {
            if (picked and std.mem.indexOfScalar(u32, only.items, pid) == null) continue;
            shown = true;
            try sh.print(1, "{d: >7} ?        00:00:00 bash\n", .{pid});
        }
        return @intFromBool(picked and !shown);
    }
    var header: std.ArrayList(u8) = .empty;
    for (cols.items) |c| try psCell(a, &header, c, null);
    if (std.mem.trim(u8, header.items, " ").len > 0) try sh.print(1, "{s}\n", .{trimEnd(header)});
    var found = false;
    for (live.items) |pid| {
        if (picked and std.mem.indexOfScalar(u32, only.items, pid) == null) continue;
        found = true;
        var line: std.ArrayList(u8) = .empty;
        for (cols.items) |c| try psCell(a, &line, c, pid);
        try sh.print(1, "{s}\n", .{trimEnd(line)});
    }
    return @intFromBool(picked and !found);
}

fn trimEnd(list: std.ArrayList(u8)) Bytes {
    assert(list.items.len <= std.math.maxInt(u32));
    assert(list.capacity >= list.items.len);
    return std.mem.trimEnd(u8, list.items, " ");
}

fn psNumber(name: Bytes, pid: u32) u32 {
    assert(name.len > 0);
    assert(pid >= main_pid);
    if (eql(name, "ppid")) return if (pid == main_pid) parent_pid else main_pid;
    if (eql(name, "pgid")) return main_pid;
    return pid;
}

/// Appends one column of `ps`: its header when `pid` is null.
fn psCell(a: Allocator, line: *std.ArrayList(u8), spec: Bytes, pid: ?u32) Error!void {
    assert(spec.len > 0);
    const eq = std.mem.indexOfScalar(u8, spec, '=');
    const name = spec[0 .. eq orelse spec.len];
    const label = if (eq) |e| spec[e + 1 ..] else ps_fields.get(name) orelse name;
    const numeric = eql(name, "pid") or eql(name, "ppid") or eql(name, "pgid");
    const text: Bytes = if (pid == null) label else if (numeric)
        try a.print("{d}", .{psNumber(name, pid.?)})
    else if (eql(name, "stat"))
        "S"
    else if (eql(name, "tty") or eql(name, "tt"))
        "?"
    else if (eql(name, "time"))
        "00:00:00"
    else if (eql(name, "user"))
        "user"
    else
        "bash";
    if (numeric) {
        try line.appendNTimes(a, ' ', 7 -| text.len);
        try line.appendSlice(a, text);
        try line.append(a, ' ');
    } else {
        try line.appendSlice(a, text);
        try line.appendNTimes(a, ' ', 9 -| text.len);
    }
    assert(line.items.len > 0);
}
