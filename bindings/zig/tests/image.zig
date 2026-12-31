//! Checkpoints a call from the custom realm that `images/ledger.js` sets up, and resumes it in
//! another process (tests/migration/image.mjs). The library links that realm in place of its own.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &.{});
    const out = &stdout.interface;
    if (args.len != 2) return error.InvalidCommand;
    var runtime = try sdk.Runtime.create(init.gpa, init.io, .{});
    defer runtime.deinit();
    if (std.mem.eql(u8, args[1], "exec")) {
        // The image replaces the module loader on an esnext realm, which has no host binding.
        var result = try runtime.js.exec("text(ledger.add(7))", .{});
        defer result.deinit();
        if (result.output.len != 1 or result.value != null) return error.Unexpected;
        try out.writeAll(result.output[0].text);
    } else if (std.mem.eql(u8, args[1], "save")) {
        const source = "ledger.add(7); text(String(await (await import('ledger')).default.settle()))";
        var first = try runtime.js.spawn(source, .{ .limits = .{ .slice = 1001 } });
        while (first.state().status == .paused) try first.proceed();
        const pending = first.state().pending;
        if (pending.len != 1 or !std.mem.eql(u8, pending[0].input, "12")) return error.WrongBalance;
        try first.snapshot(out);
        // A cell in the first one's memory starts at five even after it changed its closure.
        var second = try runtime.js.spawn("if (ledger.add(1) !== 6) throw Error()", .{ .previous = &first });
        defer second.deinit();
        if (second.state().status != .ok) return error.LeakedBalance;
    } else {
        var stdin = std.Io.File.stdin().readerStreaming(init.io, &.{});
        const bytes = try stdin.interface.allocRemaining(arena, .limited(64 << 20));
        var resumed = try runtime.js.restore(bytes);
        defer resumed.deinit();
        if (std.mem.eql(u8, args[1], "answer")) {
            try resumed.resolve(.{ .id = resumed.state().pending[0].id, .value = "30" });
            if (resumed.state().status != .paused) return error.ExpectedPause;
            try resumed.snapshot(out);
        } else if (std.mem.eql(u8, args[1], "finish")) {
            for (0..64) |_| {
                if (resumed.state().status != .paused) break;
                try resumed.proceed();
            } else return error.TooManySlices;
            const state = resumed.state();
            if (state.status != .ok or state.events.len != 1) return error.Unexpected;
            try out.writeAll(state.events[0].output.text);
        } else return error.InvalidCommand;
    }
    try out.flush();
}
