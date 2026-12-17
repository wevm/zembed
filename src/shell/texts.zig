//! The help texts of fd 10.5.1 and ripgrep 15.2.0, which `fd -h`, `fd --help`, `rg -h` and
//! `rg --help` print. `texts/help.z` holds them as one zlib stream, in that order, and
//! `texts/README.md` names where the bytes come from.
const std = @import("std");
const interp = @import("interp.zig");
const assert = std.debug.assert;
const flate = std.compress.flate;
const Shell = interp.Shell;
const Error = interp.Error;

const blob = @embedFile("texts/help.z");

/// Each text's length in the stream, in the stream's order.
const lengths = [_]u32{ 2607, 17640, 7891, 74695 };

/// The index of each text in `lengths`.
pub const fd_short: u8 = 0;
pub const fd_long: u8 = 1;
pub const rg_short: u8 = 2;
pub const rg_long: u8 = 3;

/// Writes the text at `index` to standard output.
pub fn write(sh: *Shell, index: u8) Error!void {
    assert(blob.len > 0);
    assert(index < lengths.len);
    var total: u32 = 0;
    for (lengths) |n| total += n;
    const a = sh.alloc();
    var source: std.Io.Reader = .fixed(blob);
    const window = try a.alloc(u8, flate.max_window_len);
    var stream = flate.Decompress.init(&source, .zlib, window);
    const plain = try a.alloc(u8, total);
    stream.reader.readSliceAll(plain) catch unreachable;
    var start: u32 = 0;
    for (lengths[0..index]) |n| start += n;
    const end = start + lengths[index];
    assert(end <= plain.len);
    try sh.write(1, plain[start..end]);
}
