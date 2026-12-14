//! Network.tla models one hop. The host atomically claims the key and compares request bytes.
//! Only the caller that inserted the durable claim receives fresh, never a recovering caller.

pub const Claim = enum { fresh, saved, uncertain, conflict };
pub const Action = enum { dispatch, deliver, uncertain, conflict };

/// Consume a claim once. Delivery reads the saved outcome without another dispatch.
pub fn step(claim: Claim) Action {
    return switch (claim) {
        .fresh => .dispatch,
        .saved => .deliver,
        .uncertain => .uncertain,
        .conflict => .conflict,
    };
}
