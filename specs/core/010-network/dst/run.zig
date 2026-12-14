//! Enumerate eight ticks of Network.tla. Each tick selects one owner and one of two moves.
//! An idle owner requests A or B. A live owner advances or crashes, losing its local state.
const std = @import("std");
const journal = @import("journal");

const Phase = enum { idle, ready, sent };

const Hop = struct {
    request: ?u1 = null,
    saved: bool = false,
    owners: [2]Phase = @splat(.idle),
    sends: u8 = 0,

    fn claim(self: *Hop, request: u1) journal.Claim {
        if (self.request) |winner| {
            if (winner != request) return .conflict;
            return if (self.saved) .saved else .uncertain;
        }
        std.debug.assert(self.sends == 0);
        std.debug.assert(!self.saved);
        self.request = request;
        return .fresh;
    }

    fn tick(self: *Hop, move: u2) !void {
        const phase = &self.owners[move >> 1];
        const choice: u1 = @truncate(move);
        if (phase.* == .idle) {
            const before = self.request;
            const action = journal.step(self.claim(choice));
            if (before == null) {
                if (action != .dispatch) return error.LostDispatch;
                phase.* = .ready;
            } else if (before != choice) {
                if (action != .conflict) return error.AliasedRequest;
            } else if (self.saved) {
                if (action != .deliver) return error.LostReplay;
            } else if (action != .uncertain) return error.UnsafeRecovery;
        } else if (choice == 1) {
            phase.* = .idle;
        } else if (phase.* == .ready) {
            self.sends += 1;
            phase.* = .sent;
        } else {
            std.debug.assert(phase.* == .sent);
            std.debug.assert(self.sends == 1);
            self.saved = true;
            phase.* = .idle;
        }
        if (self.sends > 1) return error.DuplicateDispatch;
    }
};

pub fn main() !void {
    const schedules = 1 << 16;
    for (0..schedules) |seed| {
        var hop: Hop = .{};
        var moves: u16 = @intCast(seed);
        for (0..8) |tick| {
            errdefer std.debug.print("seed {d}, tick {d}\n", .{ seed, tick });
            try hop.tick(@truncate(moves));
            moves >>= 2;
        }
    }
    std.debug.print("network: {d} schedules of 8 ticks\n", .{schedules});
}
