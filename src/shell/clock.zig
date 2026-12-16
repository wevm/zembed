//! Calendar arithmetic and `strftime` in UTC, as printf's `%(...)T` formats a time. The
//! civil date follows Howard Hinnant's `civil_from_days`, and the conversions follow the C
//! standard's `strftime` in the C locale.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// A UTC time broken into calendar fields.
pub const Civil = struct {
    year: i64,
    month: u8,
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,
    /// Days since Sunday, 0 to 6.
    weekday: u8,
    /// Days since January 1, 0 to 365.
    yday: u16,
};

pub const day_names = [_]Bytes{
    "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday",
};
pub const month_names = [_]Bytes{
    "January", "February", "March",     "April",   "May",      "June",
    "July",    "August",   "September", "October", "November", "December",
};

fn leap(y: i64) bool {
    return @mod(y, 4) == 0 and (@mod(y, 100) != 0 or @mod(y, 400) == 0);
}

/// Breaks seconds since the epoch into UTC calendar fields.
pub fn civil(epoch: i64) Civil {
    const days = @divFloor(epoch, 86400);
    const secs: u32 = @intCast(@mod(epoch, 86400));
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const shifted = doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096);
    const yoe = @divFloor(shifted, 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d: u8 = @intCast(doy - @divFloor(153 * mp + 2, 5) + 1);
    const m: u8 = @intCast(if (mp < 10) mp + 3 else mp - 9);
    const y = yoe + era * 400 + @intFromBool(m <= 2);
    const starts = [_]u16{ 0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334 };
    const yday = starts[m - 1] + d - 1 + @as(u16, @intFromBool(m > 2 and leap(y)));
    assert(m >= 1);
    assert(m <= 12);
    assert(d >= 1);
    assert(d <= 31);
    return .{
        .year = y,
        .month = m,
        .day = d,
        .hour = @intCast(secs / 3600),
        .minute = @intCast(secs / 60 % 60),
        .second = @intCast(secs % 60),
        .weekday = @intCast(@mod(days + 4, 7)),
        .yday = yday,
    };
}

/// Appends `fmt` with each conversion replaced by its field of `epoch` in UTC.
pub fn strftime(
    a: Allocator,
    out: *std.ArrayList(u8),
    fmt: Bytes,
    epoch: i64,
) Allocator.Error!void {
    assert(fmt.len <= max_len);
    const t = civil(epoch);
    var i: u32 = 0;
    while (i < fmt.len) : (i += 1) {
        if (fmt[i] != '%' or i + 1 >= fmt.len) {
            try out.append(a, fmt[i]);
            assert(out.items.len > 0);
            continue;
        }
        i += 1;
        const parts = composite(fmt[i]) orelse {
            try conversion(a, out, fmt[i], t, epoch);
            continue;
        };
        var k: u32 = 0;
        while (k < parts.len) : (k += 1) {
            if (parts[k] != '%') {
                try out.append(a, parts[k]);
                continue;
            }
            k += 1;
            try conversion(a, out, parts[k], t, epoch);
        }
    }
    assert(i >= fmt.len);
}

/// The conversions a composite conversion stands for. None of them is composite.
fn composite(c: u8) ?Bytes {
    return switch (c) {
        'F' => "%Y-%m-%d",
        'T', 'X' => "%H:%M:%S",
        'D', 'x' => "%m/%d/%y",
        'R' => "%H:%M",
        'r' => "%I:%M:%S %p",
        'c' => "%a %b %e %H:%M:%S %Y",
        else => null,
    };
}

fn conversion(
    a: Allocator,
    out: *std.ArrayList(u8),
    c: u8,
    t: Civil,
    epoch: i64,
) Allocator.Error!void {
    assert(t.month >= 1);
    const hour12: u8 = if (t.hour % 12 == 0) 12 else t.hour % 12;
    switch (c) {
        'Y' => try out.print(a, "{d}", .{t.year}),
        'C' => try out.print(a, "{d:0>2}", .{@as(u64, @intCast(@divFloor(t.year, 100)))}),
        'y' => try out.print(a, "{d:0>2}", .{@as(u64, @intCast(@mod(t.year, 100)))}),
        'm' => try out.print(a, "{d:0>2}", .{t.month}),
        'd' => try out.print(a, "{d:0>2}", .{t.day}),
        'e' => try out.print(a, "{d:>2}", .{t.day}),
        'H' => try out.print(a, "{d:0>2}", .{t.hour}),
        'k' => try out.print(a, "{d:>2}", .{t.hour}),
        'I' => try out.print(a, "{d:0>2}", .{hour12}),
        'l' => try out.print(a, "{d:>2}", .{hour12}),
        'M' => try out.print(a, "{d:0>2}", .{t.minute}),
        'S' => try out.print(a, "{d:0>2}", .{t.second}),
        'j' => try out.print(a, "{d:0>3}", .{t.yday + 1}),
        'u' => try out.print(a, "{d}", .{if (t.weekday == 0) 7 else t.weekday}),
        'w' => try out.print(a, "{d}", .{t.weekday}),
        'a' => try out.appendSlice(a, day_names[t.weekday][0..3]),
        'A' => try out.appendSlice(a, day_names[t.weekday]),
        'b', 'h' => try out.appendSlice(a, month_names[t.month - 1][0..3]),
        'B' => try out.appendSlice(a, month_names[t.month - 1]),
        'p' => try out.appendSlice(a, if (t.hour < 12) "AM" else "PM"),
        'P' => try out.appendSlice(a, if (t.hour < 12) "am" else "pm"),
        'Z' => try out.appendSlice(a, "UTC"),
        'z' => try out.appendSlice(a, "+0000"),
        's' => try out.print(a, "{d}", .{epoch}),
        'n' => try out.append(a, '\n'),
        't' => try out.append(a, '\t'),
        '%' => try out.append(a, '%'),
        else => {
            try out.append(a, '%');
            assert(out.items.len > 0);
            assert(out.items.len > 0);
            try out.append(a, c);
        },
    }
}
