//! Recovery.tla, R1 to R6. Decide ownership and reservation transitions for one job.
//! The host fences owners and charges any outstanding reservation before takeover.
const assert = @import("std").debug.assert;

pub const State = enum { idle, ready, reserved, released, terminal, accepted };
pub const Event = enum {
    spawn,
    reserve,
    checkpoint,
    finish,
    suspend_job,
    claim,
    takeover,
    accept_effect,
    seal_effect,
};

/// A refusal leaves the durable record untouched.
pub fn step(state: State, event: Event) ?State {
    const next: State = switch (event) {
        // R1. No work starts without a fresh reservation.
        .spawn => if (state == .idle) .ready else return null,
        .reserve => if (state == .ready) .reserved else return null,
        .checkpoint => if (state == .reserved) .ready else return null,
        // R2. A clean release needs no takeover.
        .suspend_job => if (state == .ready) .released else return null,
        .claim => if (state == .released) .ready else return null,
        // R3. The replacement owner must reserve anew.
        .takeover => if (state == .ready or state == .reserved) .ready else return null,
        // R4. The receipt seals the record.
        .finish => if (state == .reserved) .terminal else return null,
        // R5 and R6. Seal on a single reply, final delivery or incomplete takeover.
        .accept_effect => if (state == .ready) .accepted else return null,
        .seal_effect => if (state == .accepted) .terminal else return null,
    };
    assert(state != .terminal);
    assert(next != .idle);
    return next;
}

/// R6. Only the next receipt can advance a fully recorded batch.
pub fn deliver(next_call: u32, supplied: u32, cursor: u32, count: u32) ?u32 {
    if (cursor >= count or next_call != supplied) return null;
    const next = cursor + 1;
    assert(next > cursor);
    assert(next <= count);
    return next;
}
