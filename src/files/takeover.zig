//! Owner generations and effect receipts, specs/core/007-takeover. One stored head holds a
//! machine's private files, edit receipts and network receipts, so the head's token fences
//! all three at once (G1). Each claim of the head raises its generation (G2), and every
//! receipt records the generation that claimed it. Effect IDs never include a generation, so
//! a new owner finds every receipt an earlier owner wrote (G6).
//!
//! These functions decide and never act. The journal in `src/sdk/journal.zig` reads a
//! receipt, asks for a decision, then commits or answers. `tests/labs/takeover_lab.zig` walks
//! them along the state graph of `specs/core/007-takeover/tla/Takeover.tla`.
const std = @import("std");
const assert = std.debug.assert;

/// The count of claims of one machine's head. Creation holds generation 1.
pub const Generation = u64;

/// The newest receipt of one effect, as the head's journal records it.
pub const Receipt = struct {
    /// Whether the receipt names the same request, such as the same URL.
    matches: bool,
    /// Whether a reply or a reconciliation saved the outcome.
    saved: bool,
    /// Whether a reconciliation found that the request never left.
    released: bool,
    /// The generation that wrote the claim.
    claimant: Generation,
};

/// How a run proceeds with one effect.
pub const Claim = enum {
    /// No receipt holds the effect, so it may go out once.
    fresh,
    /// The saved outcome answers the run.
    saved,
    /// The effect ID names another request.
    conflict,
    /// The request may have left, and its reply is lost.
    uncertain,
};

/// The verdict on a reconciliation of one effect.
pub const Settle = enum {
    /// The evidence settles the effect.
    accepted,
    /// No receipt holds the effect.
    missing,
    /// A reply or an earlier reconciliation already settled it.
    settled,
    /// The live owner may still send it or save its reply.
    live,
};

/// Decides a claim of one effect from its newest receipt. Only a receipt that settles the
/// request, or none at all, lets it go out (G3, G4).
pub fn claim(found: ?Receipt) Claim {
    const receipt = found orelse return .fresh;
    assert(!(receipt.saved and receipt.released));
    assert(receipt.claimant != 0);
    if (!receipt.matches) return .conflict;
    if (receipt.saved) return .saved;
    // A reconciliation found that the request never left, so the next run may send it.
    if (receipt.released) return .fresh;
    // A claim without a reply means the request may have left. Never send it again.
    return .uncertain;
}

/// Whether an owner of generation `mine` may save the reply of an effect it sent. Only the
/// claimant saves a reply, and only once.
pub fn finish(found: ?Receipt, mine: Generation) bool {
    assert(mine != 0);
    const receipt = found orelse return false;
    assert(receipt.claimant != 0);
    return receipt.matches and !receipt.saved and !receipt.released and
        receipt.claimant == mine;
}

/// Decides whether an owner of generation `mine` may settle an effect from outside evidence.
/// Only an effect whose claimant a takeover fenced settles this way (G5).
pub fn reconcile(found: ?Receipt, mine: Generation) Settle {
    assert(mine != 0);
    const receipt = found orelse return .missing;
    assert(receipt.claimant != 0);
    assert(receipt.claimant <= mine);
    if (receipt.saved or receipt.released) return .settled;
    if (receipt.claimant == mine) return .live;
    return .accepted;
}

/// The generation of the owner that claims a head of generation `head`, or null when the
/// count would wrap. Every claim raises it, so receipts tell fenced owners from the live one
/// (G2).
pub fn successor(head: Generation) ?Generation {
    assert(head != 0);
    if (head == std.math.maxInt(Generation)) return null;
    const next = head + 1;
    assert(next > head);
    return next;
}
