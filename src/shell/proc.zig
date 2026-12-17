//! The `/proc/PID/stat` and `/proc/PID/status` files of the shell's own processes, which
//! Linux's proc(5) defines. The shell's processes live in its scheduler, not in a host
//! kernel, so it writes these files from their state: the pid, the parent, the process
//! group, and the signals each one ignores and catches.
//!
//! A program the shell forks reads `/proc/self` as the child it would be: the next pid,
//! whose parent is the shell. Its signals follow bash's make_child and the exec it does:
//! a trap of `''` stays ignored, a caught signal returns to its default, an asynchronous
//! list ignores SIGINT and SIGQUIT without job control, and a substitution under job
//! control ignores the terminal stop signals.
const std = @import("std");
const assert = std.debug.assert;
const interp = @import("interp.zig");
const jobs = @import("jobs.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;
const max_len = std.math.maxInt(u32);

/// One process as its proc files show it. Bit N of a signal set is signal N.
const Info = struct {
    pid: u32,
    ppid: u32,
    pgid: u32,
    comm: Bytes,
    ignored: u64,
    caught: u64,
    umask: u32,
};

const sigchld: u6 = 17;
/// SIGTSTP, SIGTTIN and SIGTTOU.
const tty_signals: u64 = (1 << 20) | (1 << 21) | (1 << 22);
/// The goldens' recorder started bash with glibc's signals 32 and 33 ignored, which bash
/// names in no table, so only the proc files show them.
const host_ignored: u64 = (1 << 32) | (1 << 33);

/// Reads a file under `/proc`. Only the stat and status files of the shell's processes
/// exist, and every other path is missing.
pub fn read(sh: *Shell, a: Allocator, path: Bytes) Error!Bytes {
    assert(std.mem.startsWith(u8, path, "/proc/"));
    assert(path.len <= max_len);
    const rest = path["/proc/".len..];
    const slash = std.mem.findScalar(u8, rest, '/') orelse return error.NotFound;
    const who = rest[0..slash];
    const file = rest[slash + 1 ..];
    const info = find(sh, who) orelse return error.NotFound;
    if (std.mem.eql(u8, file, "stat")) return stat(a, info);
    if (std.mem.eql(u8, file, "status")) return status(a, info);
    return error.NotFound;
}

/// The process `who` names: `self`, or a pid of the shell's processes.
fn find(sh: *Shell, who: Bytes) ?Info {
    assert(who.len <= max_len);
    assert(sh.env.pid >= jobs.main_pid);
    const self = reader(sh);
    if (std.mem.eql(u8, who, "self")) return self;
    const pid = std.fmt.parseInt(u32, who, 10) catch return null;
    if (pid == self.pid) return self;
    if (pid == sh.env.pid) return shellInfo(sh);
    const k = sh.kernel orelse return null;
    for (k.procs.items) |p| {
        if (p.pid == pid and p.state != .done) return shellInfo(p.sh);
    }
    return null;
}

/// The process that reads the file: the program the current command forks, or the shell.
fn reader(sh: *Shell) Info {
    assert(sh.env.pid >= jobs.main_pid);
    const name = sh.forkedProgram() orelse return shellInfo(sh);
    const next = if (sh.kernel) |k| k.next_pid else sh.env.pid + 1;
    assert(next > sh.env.pid or sh.kernel != null);
    // A job control shell puts each command in a process group of its own.
    const leads = sh.env.options.monitor and sh.subshell == 0;
    return .{
        .pid = next,
        .ppid = sh.env.pid,
        .pgid = if (leads) next else sh.env.pgid,
        .comm = base(name),
        .ignored = ignoredBy(sh),
        .caught = 0,
        .umask = sh.env.umask,
    };
}

fn shellInfo(sh: *Shell) Info {
    assert(sh.env.pid >= jobs.main_pid);
    assert(sh.env.traps.len > sigchld);
    var caught: u64 = @as(u64, 1) << sigchld;
    for (sh.env.traps, 0..) |t, n| {
        if (n == 0 or n >= 64) continue;
        if (t != null and t.?.len > 0) caught |= @as(u64, 1) << @intCast(n);
    }
    return .{
        .pid = sh.env.pid,
        .ppid = sh.env.ppid,
        .pgid = sh.env.pgid,
        .comm = base(sh.env.arg0),
        .ignored = ignoredBy(sh) & ~caught,
        .caught = caught,
        .umask = sh.env.umask,
    };
}

/// The signals a program the shell forks starts with ignored.
fn ignoredBy(sh: *Shell) u64 {
    assert(sh.env.traps.len >= 64);
    var out = sh.env.ignored | host_ignored;
    for (sh.env.traps, 0..) |t, n| {
        if (n == 0 or n >= 64) continue;
        const bit = @as(u64, 1) << @intCast(n);
        if (t != null and t.?.len == 0) out |= bit;
        if (t == null and sh.env.async_ignored & bit != 0) out |= bit;
    }
    if (sh.env.tty_ignored) out |= tty_signals;
    assert(out & 1 == 0);
    return out;
}

/// The name proc(5) shows: the last path part, cut to 15 bytes.
fn base(name: Bytes) Bytes {
    assert(name.len <= max_len);
    const slash = std.mem.findScalarLast(u8, name, '/');
    const tail = if (slash) |s| name[s + 1 ..] else name;
    const out = tail[0..@min(tail.len, 15)];
    assert(out.len <= 15);
    return out;
}

/// proc(5)'s one-line stat file, whose fields 31 to 34 hold the signal sets in decimal.
fn stat(a: Allocator, info: Info) Error!Bytes {
    assert(info.pid >= jobs.main_pid);
    assert(info.comm.len <= 15);
    const head = try a.print(
        "{d} ({s}) R {d} {d} {d} 0 -1 4194304 0 0 0 0 0 0 0 0 20 0 1 0 0 0 0 " ++
            "18446744073709551615 0 0 0 0 0 ",
        .{ info.pid, info.comm, info.ppid, info.pgid, jobs.main_pid },
    );
    return a.print("{s}0 0 {d} {d} 0 0 0 17 0 0 0 0 0 0 0 0 0 0 0 0 0 0\n", .{
        head,
        info.ignored >> 1,
        info.caught >> 1,
    });
}

/// proc(5)'s status file, whose SigIgn and SigCgt lines hold the signal sets in hex.
fn status(a: Allocator, info: Info) Error!Bytes {
    assert(info.pid >= jobs.main_pid);
    assert(info.comm.len <= 15);
    const ids = try a.print(
        "Name:\t{s}\nUmask:\t{o:0>4}\nState:\tR (running)\nTgid:\t{d}\nNgid:\t0\n" ++
            "Pid:\t{d}\nPPid:\t{d}\nTracerPid:\t0\n",
        .{ info.comm, info.umask, info.pid, info.pid, info.ppid },
    );
    const users = "Uid:\t1000\t1000\t1000\t1000\nGid:\t1000\t1000\t1000\t1000\n" ++
        "FDSize:\t64\nGroups:\t1000 \n";
    const ns = try a.print(
        "NStgid:\t{d}\nNSpid:\t{d}\nNSpgid:\t{d}\nNSsid:\t{d}\nThreads:\t1\nSigQ:\t0/31413\n",
        .{ info.pid, info.pid, info.pgid, jobs.main_pid },
    );
    const signals = try a.print(
        "SigPnd:\t0000000000000000\nShdPnd:\t0000000000000000\n" ++
            "SigBlk:\t0000000000000000\nSigIgn:\t{x:0>16}\nSigCgt:\t{x:0>16}\n",
        .{ info.ignored >> 1, info.caught >> 1 },
    );
    const tail = "CapInh:\t0000000000000000\nCapPrm:\t0000000000000000\n" ++
        "CapEff:\t0000000000000000\nCapBnd:\t000001ffffffffff\nCapAmb:\t0000000000000000\n" ++
        "NoNewPrivs:\t0\nSeccomp:\t0\nvoluntary_ctxt_switches:\t1\n" ++
        "nonvoluntary_ctxt_switches:\t0\n";
    return std.mem.concat(a, u8, &.{ ids, users, ns, signals, tail });
}
