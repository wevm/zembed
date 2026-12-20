//! Intl.DateTimeFormat's format operations for `intl.zig`'s dispatch: format, formatToParts,
//! formatRange and formatRangeToParts over a resolved option list (`date.zig`).
//!
//! As V8 does, every result has plain spaces where ICU's patterns and names have U+202F:
//! text, parts and ranges alike.

const std = @import("std");
const assert = std.debug.assert;
const data = @import("data.zig");
const datefmt = @import("datefmt.zig");
const daterange = @import("daterange.zig");
const parts_mod = @import("parts.zig");
const spec_mod = @import("spec.zig");

const Writer = std.Io.Writer;

fn timeValue(text: []const u8) f64 {
    return std.fmt.parseFloat(f64, text) catch std.math.nan(f64);
}

/// Formats time value `x_text`, or the range to `y_text` when it is not empty, as text or as
/// encoded parts.
pub fn format(c: *spec_mod.Ctx, source: data.Source, spec: spec_mod.Spec, x_text: []const u8, y_text: []const u8, as_parts: bool, w: *Writer) spec_mod.Fault!void {
    const x = timeValue(x_text);
    const y = if (y_text.len > 0) timeValue(y_text) else x;
    if (!datefmt.valid(x) or !datefmt.valid(y)) return c.range("Invalid time value", .{});
    const env = datefmt.Env.init(source, spec);
    var p: parts_mod.Parts = .{};
    if (y_text.len > 0) {
        _ = daterange.format(&env, x, y, &p);
    } else {
        const pattern = spec.str("@pattern", "");
        datefmt.formatPattern(&env, x, pattern, pattern, &p, .none);
    }
    if (p.full) return c.range("Intl.DateTimeFormat result too long", .{});
    const start = w.end;
    const written = if (as_parts) p.writeEncoded(w) else p.writeText(w);
    written catch return error.NoSpace;
    // U+202F is E2 80 AF, and a space takes its first byte and drops the other two.
    var out = start;
    var i = start;
    while (i < w.end) {
        if (i + 3 <= w.end and std.mem.eql(u8, w.buffer[i..][0..3], "\u{202f}")) {
            w.buffer[out] = ' ';
            out += 1;
            i += 3;
            continue;
        }
        w.buffer[out] = w.buffer[i];
        out += 1;
        i += 1;
    }
    assert(out <= w.end);
    w.end = out;
}
