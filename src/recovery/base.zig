//! Keep the copy reactor independent of both interpreters and their scratch space.
pub const copies_only = true;

comptime {
    _ = @import("bridge.zig");
}
