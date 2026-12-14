//! Decide a journal request from one host observation, per specs/core/008-mounts (M1 to M9).
//! The host owns the binding, fence, journal and revision checks and applies the decision.
const assert = @import("std").debug.assert;

pub const Record = enum { vacant, intent, saved };
pub const Op = enum { append, replace, create };
pub const Action = enum { reject_binding, fenced, conflict, uncertain, replay, retry, commit };

/// An exact request matches the journal entry in full. A vacant key ignores exactness.
pub fn decide(
    binding_matches: bool,
    epoch_matches: bool,
    exact: bool,
    record: Record,
    revision_matches: bool,
    op: Op,
    present: bool,
) Action {
    // M1 and M2 guard even a saved result.
    if (!binding_matches) return .reject_binding;
    if (!epoch_matches) return .fenced;

    // M3 to M5 consult the journal before the revision, which the write itself can change.
    if (record != .vacant and !exact) return .conflict;
    if (record == .intent) return .uncertain;
    if (record == .saved) return .replay;

    // M6 to M9 allow only an append to retry. Presence matters only for a fresh create.
    assert(record == .vacant);
    if (!revision_matches) return if (op == .append) .retry else .conflict;
    if (op == .create and present) return .conflict;
    assert(revision_matches);
    return .commit;
}
