//! Serve the effect journal without linking the shell or Python interpreters.
pub const copies_only = true;
pub const journal = true;

comptime {
    _ = @import("bridge.zig");
}
