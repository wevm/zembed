//! Recovery.tla, R1 to R7. Decide ownership and reservation transitions for one job.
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
        // R3. Reclaim ordinary work only. R7 routes accepted file requests to finish.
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

pub const FileEvent = union(enum) { reserve, advance, approve: u32, settle: u32, takeover };
pub const FilePlan = enum { reserve, advance, dispatch, settle, claim, uncertain };

/// R7. The host checks the binding and exact approval bytes before it passes the request ID.
/// Only a fresh commit of dispatch permits one send. Reading a reservation never permits one.
pub fn file(state: State, pending: ?u32, event: FileEvent) ?FilePlan {
    const plan: FilePlan = switch (event) {
        .reserve => if (state == .ready and pending == null) .reserve else return null,
        .advance => if (state == .reserved and pending == null) .advance else return null,
        .approve => |id| if (state == .ready and pending == id) .dispatch else return null,
        .settle => |id| if (state == .reserved and pending == id) .settle else return null,
        .takeover => switch (state) {
            .ready => .claim,
            .reserved => if (pending != null) .uncertain else .claim,
            else => return null,
        },
    };
    assert(state != .terminal);
    if (plan == .dispatch) assert(state == .ready);
    if (plan == .uncertain) assert(state == .reserved);
    return plan;
}

/// R6. Only the next receipt can advance a fully recorded batch.
pub fn deliver(next_call: u32, supplied: u32, cursor: u32, count: u32) ?u32 {
    if (cursor >= count or next_call != supplied) return null;
    const next = cursor + 1;
    assert(next > cursor);
    assert(next <= count);
    return next;
}
