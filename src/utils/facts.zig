//! Virtual facts come from the current call, never the host process or its clock.
const std = @import("std");
const c = @import("context.zig");
const Bytes = []const u8;
pub const names = [_]Bytes{ "date", "hostname", "id", "nproc", "uname", "which", "whoami" };

fn eq(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

const Date = struct { seconds: ?u64, format: Bytes };

fn parseDate(args: c.Args) ?Date {
    var rest = args;
    if (rest.len > 0 and eq(rest[0], "-u")) rest = rest[1..];
    var seconds: ?u64 = null;
    if (rest.len >= 2 and eq(rest[0], "-d")) {
        if (rest[1].len < 2 or rest[1][0] != '@') return null;
        seconds = std.fmt.parseUnsigned(u64, rest[1][1..], 10) catch return null;
        if (seconds.? > 253402300799) return null;
        rest = rest[2..];
    }
    if (rest.len != 1) return null;
    if (!eq(rest[0], "+%s") and !eq(rest[0], "+%F") and !eq(rest[0], "+%T")) return null;
    return .{ .seconds = seconds, .format = rest[0] };
}

pub fn accepts(name: Bytes, args: c.Args) bool {
    if (eq(name, "date")) return parseDate(args) != null;
    if (!eq(name, "which")) return args.len == 0;
    for (args) |arg| {
        if (arg.len == 0 or arg[0] == '-' or std.mem.findAny(u8, arg, "/\x00") != null)
            return false;
    }
    return args.len != 0;
}

fn fact(ctx: c.Context, key: Bytes) c.Error!Bytes {
    for (ctx.facts) |entry| if (eq(entry.name, key)) return entry.value;
    return error.Denied;
}

pub fn run(name: Bytes, ctx: c.Context) c.Error!u8 {
    if (eq(name, "which")) {
        var status: u8 = 0;
        for (ctx.args) |arg| {
            for (ctx.commands) |command| {
                if (!eq(std.fs.path.basenamePosix(command), arg)) continue;
                try ctx.out.print("{s}\n", .{command});
                break;
            } else status = 1;
        }
        return status;
    }
    if (!eq(name, "date")) {
        try ctx.out.print("{s}\n", .{try fact(ctx, name)});
        return 0;
    }
    const date = parseDate(ctx.args) orelse return error.Unsupported;
    const seconds = date.seconds orelse
        std.fmt.parseUnsigned(u64, try fact(ctx, "date"), 10) catch return error.Unsupported;
    if (seconds > 253402300799) return error.Unsupported;
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    if (eq(date.format, "+%s")) {
        try ctx.out.print("{d}\n", .{seconds});
    } else if (eq(date.format, "+%F")) {
        const year = epoch.getEpochDay().calculateYearDay();
        const md = year.calculateMonthDay();
        try ctx.out.print("{d}-{d:0>2}-{d:0>2}\n", .{ year.year, md.month.numeric(), md.day_index + 1 });
    } else {
        const day = epoch.getDaySeconds();
        try ctx.out.print("{d:0>2}:{d:0>2}:{d:0>2}\n", .{
            day.getHoursIntoDay(), day.getMinutesIntoHour(), day.getSecondsIntoMinute(),
        });
    }
    return 0;
}
