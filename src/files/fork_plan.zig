//! The apply gate for a frozen review, specs/core/007-forks, laws R1 through R3.
//! The caller binds the parent and review before this gate. No live branch enters it.
const assert = @import("std").debug.assert;

pub const Decision = enum { conflict, denied, publish };

pub fn decide(base: u32, current: u32, allowed: bool) Decision {
    // R1. Revisions distinguish a restored value from an untouched parent.
    if (base != current) return .conflict;
    assert(base == current);
    return authorize(allowed);
}

pub fn authorize(allowed: bool) Decision {
    // R2. Only a current review reaches the permission gate.
    if (!allowed) return .denied;
    // R3. Publish the review, not a fresh diff.
    assert(allowed);
    return .publish;
}
