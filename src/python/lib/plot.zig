//! One finite line on linear axes. The SVG omits labels, ticks and metadata.
//! The VM owns the figure and submits the returned bytes through ordinary file policy.
const std = @import("std");
const Value = @import("../value.zig").Value;
const Error = @import("../value.zig").Error;

const Style = struct {
    width: f64,
    height: f64,
    left: f64,
    right: f64,
    bottom: f64,
    top: f64,
    margin: f64,
    stroke: []const u8,
};
const style: Style = @import("line_v1.zon");

const Axis = struct {
    low: f64,
    span: f64,

    fn measure(values: []const Value) Error!Axis {
        std.debug.assert(values.len > 0);
        var low = try number(values[0]);
        var high = low;
        for (values[1..]) |v| {
            const n = try number(v);
            low = @min(low, n);
            high = @max(high, n);
        }
        std.debug.assert(high >= low);
        // Roundoff around a constant must not stretch one ulp to the entire canvas.
        const scale = @max(@abs(low), @abs(high));
        if (scale < 1e21 * std.math.floatMin(f64) or high - low <= scale * 1e-15) {
            return .{ .low = low, .span = 0 };
        }
        const span = high - low;
        if (!std.math.isFinite(span)) return error.OverflowError;
        return .{ .low = low, .span = span };
    }

    fn project(axis: Axis, v: Value, start: f64, end: f64) Error!f64 {
        std.debug.assert(axis.span >= 0);
        const unit = if (axis.span == 0) 0.5 else ((try number(v)) - axis.low) / axis.span;
        const scaled = (unit + style.margin) / (1 + 2 * style.margin);
        if (!std.math.isFinite(scaled)) return error.ValueError;
        return start + (end - start) * scaled;
    }
};

fn number(value: Value) Error!f64 {
    return switch (value) {
        .int => |n| @floatFromInt(n),
        .float => |n| if (std.math.isFinite(n)) n else error.ValueError,
        else => error.TypeError,
    };
}

pub fn svg(ctx: anytype, args: []const Value) Error!Value {
    if (args.len != 2 or args[0] != .list or args[1] != .list) return error.TypeError;
    const xs = args[0].list;
    const ys = args[1].list;
    if (xs.len == 0 or xs.len != ys.len) return error.ValueError;
    // Each point needs one path command and two coordinates of at most ten bytes each.
    const count = std.math.cast(u32, xs.len) orelse return error.LimitExceeded;
    const capacity = std.math.mul(u32, count, 24) catch return error.LimitExceeded;
    const total = std.math.add(u32, capacity, 512) catch return error.LimitExceeded;
    try ctx.charge(total);
    const horizontal = try Axis.measure(xs);
    const vertical = try Axis.measure(ys);
    const left = style.width * style.left;
    const top = style.height * (1 - style.top);
    const right = style.width * style.right;
    const bottom = style.height * (1 - style.bottom);
    var out = std.Io.Writer.fixed(try ctx.alloc.alloc(u8, total));
    const header = comptime blk: {
        @setEvalBranchQuota(100000);
        break :blk std.fmt.comptimePrint(
            \\<svg xmlns="http://www.w3.org/2000/svg" width="{d}pt" height="{d}pt" viewBox="0 0 {d} {d}">
            \\<rect width="100%" height="100%" fill="white"/>
            \\<rect x="{d:.6}" y="{d:.6}" width="{d:.6}" height="{d:.6}" fill="none" stroke="black"/>
            \\<path fill="none" stroke="{s}" stroke-width="1.5" d="
        , .{
            style.width,  style.height, style.width,  style.height,
            left,         top,          right - left, bottom - top,
            style.stroke,
        });
    };
    out.writeAll(header) catch return error.LimitExceeded;
    for (xs, ys, 0..) |x, y, i| {
        const px = try horizontal.project(x, left, right);
        const py = try vertical.project(y, bottom, top);
        out.writeByte(if (i == 0) 'M' else 'L') catch return error.LimitExceeded;
        try coordinate(&out, px);
        out.writeByte(' ') catch return error.LimitExceeded;
        try coordinate(&out, py);
    }
    out.writeAll("\"/>\n</svg>\n") catch return error.LimitExceeded;
    std.debug.assert(out.end <= total);
    return .{ .str = out.buffered() };
}

fn coordinate(out: *std.Io.Writer, point: f64) Error!void {
    std.debug.assert(point > 0);
    std.debug.assert(point < 1000);
    const scaled = point * 1e6;
    const rounded = @round(scaled);
    // Below 1e9, one ulp is under 1.2e-7. Near a tie, retain decimal rounding
    // from the shortest representation rather than rounding the binary product.
    if (@abs(scaled - rounded) >= 0.5 - 1e-6) {
        out.print("{d:.6}", .{point}) catch return error.LimitExceeded;
        return;
    }
    var n: u32 = @intFromFloat(rounded);
    var buf: [10]u8 = undefined;
    var pos: u32 = buf.len;
    while (pos > 0) {
        pos -= 1;
        if (pos == 3) {
            buf[pos] = '.';
            continue;
        }
        buf[pos] = '0' + @as(u8, @intCast(n % 10));
        n /= 10;
        if (pos < 3 and n == 0) break;
    }
    std.debug.assert(n == 0);
    out.writeAll(buf[pos..]) catch return error.LimitExceeded;
}
