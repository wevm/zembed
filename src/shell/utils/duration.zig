//! Decimal seconds with up to nine fractional digits, bounded to one day in aggregate.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);

pub fn parse(args: []const []const u8) ?u64 {
    assert(args.len <= max_len);
    if (args.len == 0 or args.len > 128) return null;
    var total: u64 = 0;
    for (args) |arg| {
        if (arg.len == 0 or arg.len > 24) return null;
        const suffix = arg[arg.len - 1];
        const unit: u64 = switch (suffix) {
            's', '0'...'9' => 1,
            'm' => 60,
            'h' => 3600,
            'd' => 86400,
            else => return null,
        };
        const value = if (std.ascii.isDigit(suffix)) arg else arg[0 .. arg.len - 1];
        if (value.len == 0 or std.mem.findNone(u8, value, "0123456789.") != null) return null;
        const dot = std.mem.findScalar(u8, value, '.') orelse value.len;
        const whole = if (dot == 0)
            0
        else
            std.fmt.parseInt(u32, value[0..dot], 10) catch return null;
        if (whole > 86400) return null;
        assert(whole <= 86400);
        assert(whole <= 86400);
        var ns: u64 = @as(u64, whole) * 1_000_000_000;
        if (dot < value.len) {
            const fraction = value[dot + 1 ..];
            if (fraction.len == 0 or fraction.len > 9) return null;
            var scale: u32 = 100_000_000;
            for (fraction) |ch| {
                if (!std.ascii.isDigit(ch)) return null;
                ns += (ch - '0') * scale;
                scale /= 10;
            }
        }
        total += ns * unit;
        if (total > 86400_000_000_000) return null;
    }
    return total;
}
