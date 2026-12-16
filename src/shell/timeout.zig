//! The `timeout` and `sleep` commands, as GNU coreutils 9.4 behaves, on the shell's virtual
//! time. GNU coreutils manual, "timeout invocation" and "sleep invocation".
//!
//! No command takes real time, so time passes only in `sleep`. A `sleep` longer than the
//! time a `timeout` has left sends that timeout's signal to the shell, which ends the
//! subshell the timeout runs its command in. The timeout then reports 124.
const std = @import("std");
const jobs = @import("jobs.zig");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const interp = @import("interp.zig");
const builtins = @import("builtins.zig");
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;

/// The longest duration either command reads: about 292 years in nanoseconds.
const max_ns: f64 = 9.2e18;

/// Reads a duration with an optional `s`, `m`, `h` or `d` suffix. Returns nanoseconds.
fn duration(text: Bytes) ?u64 {
    assert(text.len <= max_len);
    if (text.len == 0 or text.len > 64) return null;
    const infinite = std.mem.eql(u8, text, "inf") or std.mem.eql(u8, text, "infinity");
    if (infinite) return @intFromFloat(max_ns);
    const last = text[text.len - 1];
    const unit: f64 = switch (last) {
        's' => 1,
        'm' => 60,
        'h' => 3600,
        'd' => 86400,
        // Another letter is no unit, as `1x` is no interval.
        else => if (std.ascii.isAlphabetic(last)) return null else 1,
    };
    const number = if (std.ascii.isAlphabetic(last)) text[0 .. text.len - 1] else text;
    if (number.len == 0 or !(std.ascii.isDigit(number[0]) or number[0] == '.')) return null;
    const value = std.fmt.parseFloat(f64, number) catch return null;
    if (std.math.isNan(value) or value < 0) return null;
    assert(unit >= 1);
    return @intFromFloat(@min(value * unit * 1e9, max_ns));
}

fn usage(sh: *Shell, name: Bytes, comptime fmt: []const u8, args: anytype, status: u8) u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    const text = a.print("{s}: " ++ fmt ++ "\nTry '{s} --help' for more information.\n", .{name} ++
        args ++ .{name}) catch return status;
    sh.write(2, text) catch {};
    assert(text.len > name.len);
    return status;
}

/// Runs `sleep` on the virtual clock. A pending `timeout` whose time runs out first sends
/// its signal, and the sleep ends with that signal's status.
pub fn sleep(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    if (argv.len == 1) return usage(sh, "sleep", "missing operand", .{}, 1);
    // A leading `--` ends the options, which sleep otherwise has none of. GNU sleep exits 0
    // when nothing follows it.
    const operands = if (std.mem.eql(u8, argv[1], "--")) argv[2..] else argv[1..];
    var total: u64 = 0;
    for (operands) |arg| {
        const ns = duration(arg) orelse
            return usage(sh, "sleep", "invalid time interval \u{2018}{s}\u{2019}", .{arg}, 1);
        total +|= ns;
    }
    const live = sh.timeouts[0..sh.timeout_count];
    assert(live.len <= sh.timeouts.len);
    var first: ?u32 = null;
    for (live, 0..) |t, k| {
        if (t.fired or t.left_ns >= total) continue;
        if (first == null or t.left_ns < live[first.?].left_ns) first = @intCast(k);
    }
    const spent = if (first) |k| live[k].left_ns else total;
    sh.now +|= @intCast(@min(spent, std.math.maxInt(i64)));
    for (live) |*t| t.left_ns -|= spent;
    jobs.sleep(sh);
    const k = first orelse return 0;
    live[k].fired = true;
    sh.signal = live[k].sig;
    assert(live[k].left_ns == 0);
    return 128 + live[k].sig;
}

const Options = struct { sig: u8 = 15, preserve: bool = false };

/// Runs `timeout`: its command runs in a subshell with a deadline that `sleep` reads.
pub fn timeout(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    var o: Options = .{};
    var k: u32 = 1;
    while (k < argv.len and argv[k].len > 1 and argv[k][0] == '-') : (k += 1) {
        const arg = argv[k];
        if (std.mem.eql(u8, arg, "--")) {
            k += 1;
            break;
        }
        if (std.mem.eql(u8, arg, "--preserve-status")) {
            o.preserve = true;
        } else if (std.mem.eql(u8, arg, "--foreground") or std.mem.eql(u8, arg, "-v") or
            std.mem.eql(u8, arg, "--verbose"))
        {} else if (option(arg)) |name| {
            const v = attached(arg) orelse blk: {
                k += 1;
                const missing = "option requires an argument -- '{c}'";
                if (k >= argv.len) return usage(sh, "timeout", missing, .{name}, 125);
                break :blk argv[k];
            };
            if (name == 's') {
                const n = builtins.signalSpec(sh, v) orelse
                    return usage(sh, "timeout", "{s}: invalid signal", .{v}, 125);
                if (n == 0 or n > 64) return usage(sh, "timeout", "{s}: invalid signal", .{v}, 125);
                o.sig = @intCast(n);
            }
        } else return usage(sh, "timeout", "invalid option -- '{s}'", .{arg[1..]}, 125);
    }
    if (k >= argv.len) return usage(sh, "timeout", "missing operand", .{}, 125);
    const ns = duration(argv[k]) orelse
        return usage(sh, "timeout", "invalid time interval \u{2018}{s}\u{2019}", .{argv[k]}, 125);
    if (k + 1 >= argv.len) return usage(
        sh,
        "timeout",
        "missing operand after \u{2018}{s}\u{2019}",
        .{argv[k]},
        125,
    );
    if (sh.timeout_count >= interp.max_timeouts) return error.Limit;
    assert(sh.timeout_count < interp.max_timeouts);
    return try start(sh, index, argv[k + 1 ..], ns, o);
}

/// The value written in the same word as its option, as `-sKILL` or `--signal=KILL`.
fn attached(arg: Bytes) ?Bytes {
    assert(arg.len <= max_len);
    assert(arg.len > 1);
    if (std.mem.findScalar(u8, arg, '=')) |e| return arg[e + 1 ..];
    if (arg[1] != '-' and arg.len > 2) return arg[2..];
    return null;
}

/// The letter of a timeout option that takes a value.
fn option(arg: Bytes) ?u8 {
    assert(arg.len <= max_len);
    if (std.mem.startsWith(u8, arg, "--signal")) return 's';
    if (std.mem.startsWith(u8, arg, "--kill-after")) return 'k';
    if (arg[1] == 's' or arg[1] == 'k') return arg[1];
    return null;
}

fn start(sh: *Shell, index: u32, command: []const Bytes, ns: u64, o: Options) Error!?u8 {
    assert(command.len > 0);
    const a = sh.alloc();
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(a, "( ");
    for (command) |arg| {
        try s.appendSlice(a, try builtins.shellQuote(a, arg));
        try s.append(a, ' ');
        assert(s.items.len > 0);
    }
    try s.appendSlice(a, ")\n");
    try sh.pushProgram(s.items, .eval);
    // A zero duration turns the timeout off.
    const left = if (ns == 0) std.math.maxInt(u64) else ns;
    sh.timeouts[sh.timeout_count] = .{
        .frame = @intCast(index),
        .left_ns = left,
        .sig = o.sig,
        .preserve = o.preserve,
        .fired = false,
    };
    sh.timeout_count += 1;
    assert(sh.timeout_count <= interp.max_timeouts);
    return null;
}
