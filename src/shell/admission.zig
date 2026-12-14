//! Whole-script admission follows SH-000 and laws A1 to A4 in specs/shell/002-admission.
//! The caller completes preflight before this decision and checks resources again at use.
const assert = @import("std").debug.assert;

pub const Decision = enum { inspect, deny, reject, dispatch };

/// Only dispatch permits the caller to start the script.
pub fn decide(supported: bool, denied: bool, execute: bool) Decision {
    // A1. Inspection reports the findings without acting on them.
    if (!execute) return .inspect;
    // A2. A known denial takes priority over any missing command.
    if (denied) return .deny;
    // A3. No supported prefix may run on its own.
    if (!supported) return .reject;
    // A4. Dispatch requires all three conditions.
    assert(execute);
    assert(!denied);
    assert(supported);
    return .dispatch;
}
