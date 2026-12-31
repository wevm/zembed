//! Call one tool from the shell, Python and JavaScript, on the files they share.
const std = @import("std");
const sdk = @import("sdk");

const Market = struct {
    fn price(_: ?*anyopaque, _: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        const tea = std.mem.eql(u8, call.input, "\"tea\"");
        return .{ .value = if (tea) "21" else "4" };
    }
};

pub fn main(init: std.process.Init) !void {
    var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
        .tools = &.{ sdk.fs(.{}), sdk.javascript(.{}), sdk.python(), sdk.sh(), sdk.tool(.{
            .name = "market",
            .actions = &.{.{ .name = "price", .run = Market.price }},
        }) },
    });
    defer runtime.deinit();

    // Each script adds a price to the total in the shared file.
    var shell = try runtime.sh.exec("market.price tea > total.txt");
    shell.deinit();
    var python = try runtime.py.exec(
        \\total = int(open("total.txt").read()) + tools.market.price("milk")
        \\open("total.txt", "w").write(str(total))
    , .{});
    python.deinit();
    var result = try runtime.js.exec(
        \\const total = await tools.fs.readFile('total.txt', 'utf8')
        \\text(Number(total) + (await tools.market.price('tea')))
    , .{});
    defer result.deinit();
    std.debug.assert(std.mem.eql(u8, result.output[0].text, "46"));
    std.debug.print("{s}\n", .{result.output[0].text}); // 46
}
