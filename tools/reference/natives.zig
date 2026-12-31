//! Writes the interpreter's table of natives, one line for each in the table's order: the tag of its
//! owner, the class (or the owner again), its name, its kind and its fewest arguments.
//! `tools/reference/names.py` keeps the lines as `blood/tools/pylib/natives.txt`.
const std = @import("std");
const natives = @import("natives.zig");

pub fn main(init: std.process.Init) !void {
    var buffer: [1 << 16]u8 = undefined;
    var file = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &file.interface;
    for (natives.all) |entry| {
        const owner = switch (entry.owner) {
            .class => |class| @tagName(class),
            else => @tagName(entry.owner),
        };
        try out.print("{t} {s} {s} {t} {d}\n", .{ entry.owner, owner, entry.name, entry.kind, entry.min });
    }
    try out.flush();
}
