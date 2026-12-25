//! Let a script fetch a price through one registered transport, then replay its receipt.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var store = try sdk.stores.memory(init.gpa, init.io);
    defer store.deinit();
    var sent: u32 = 0;
    var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
        .store = &store,
        .permissions = .{ .net = &.{"api.example.org"} },
        .tools = &.{sdk.network(.{ .context = &sent, .send = send })},
    });
    defer runtime.deinit();

    // Guest fetch calls this action. Each hop passes the grant before the transport sees it.
    const job =
        \\const quote = await tools.net.fetch({ url: 'https://api.example.org/price' })
        \\text(2 * Number(quote.body))
    ;
    var result = try runtime.js.exec(job, .{ .id = "quote-1" });
    defer result.deinit();
    std.debug.print("{s}\n", .{result.output[0].text});

    // A rerun under the same name reads the saved reply from the store.
    var again = try runtime.js.exec(job, .{ .id = "quote-1" });
    defer again.deinit();
    std.debug.assert(sent == 1);

    // Only a reply an earlier owner lost waits for reconciliation, and this store holds none.
    var arena: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena.deinit();
    std.debug.assert((try runtime.net.uncertain(arena.allocator())).len == 0);
}

// A local transport. A real one sends the request with an HTTP client.
fn send(context: ?*anyopaque, _: std.Io, hop: sdk.Runtime.Network.Hop) std.Io.Cancelable!sdk.Runtime.Network.Reply {
    const sent: *u32 = @ptrCast(@alignCast(context.?));
    sent.* += 1;
    const body = hop.allocator.dupe(u8, "21") catch return .{ .message = "Tool failed" };
    return .{ .response = .{ .status = 200, .body = body } };
}
