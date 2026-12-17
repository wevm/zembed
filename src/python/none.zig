//! Python's place in a core built without it. The SDK refuses the `py` tool when this module
//! stands in for `root.zig`, so no machine ever runs. JavaScript hosts link it into the core
//! modules that sandboxes without `py` load.

/// Marks the stand-in. The SDK checks it with `@hasDecl` before it installs `py`.
pub const unavailable = true;
