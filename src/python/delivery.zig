//! Python's single pending request per VM, per specs/python/009-delivery (D1 to D4).
//! The host protocol belongs to Zembed, not Python's language semantics.
const std = @import("std");
const assert = std.debug.assert;

pub const State = struct {
    id: u32 = 0,
    pending: bool = false,

    /// Reserve a fresh ID or leave the previous reservation intact.
    pub fn issue(self: *State) error{ Busy, LimitExceeded }!u32 {
        // D1 and D2. The last ID stays busy until its reply arrives.
        if (self.pending) return error.Busy;
        if (self.id == std.math.maxInt(u32)) return error.LimitExceeded;
        assert(!self.pending);
        self.id += 1;
        self.pending = true;
        assert(self.id != 0);
        return self.id;
    }

    /// Release the continuation exactly once for this request.
    pub fn accept(self: *State, id: u32) error{Stale}!void {
        // D3 and D4. Keep the ID after settlement to prevent reuse.
        if (!self.pending or self.id != id) return error.Stale;
        assert(self.id != 0);
        self.pending = false;
        assert(!self.pending);
    }
};
