//! Python as the SDK's unit of a split core sees it (src/abi/unit.zig): the types that
//! `src/sdk/python.zig` names, from `root.zig` itself. `split` makes that file run Python in
//! Python's own unit (src/sdk/python_unit.zig).
const real = @import("python_impl");

/// Marks the facade. `src/sdk/python.zig` checks it with `@hasDecl`.
pub const split = true;

pub const Options = real.Options;
pub const Host = real.Host;
pub const Clock = real.Clock;
