//! Compare typed cells with plain modules. A leading throw keeps the fuzzer
//! out of user code even when an edit turns a type into an expression.
const std = @import("std");
const backend = @import("cell");

test "type erasure preserves fuel and call order at every host stop" {
    const limits: backend.Limits = .{ .memory_bytes = 4 << 20, .seed = 1 };
    var js = try backend.Cell.open(limits);
    defer js.close();
    var ts = try backend.Cell.open(limits);
    defer ts.close();
    const plain =
        \\const id = (x) => x;
        \\const n = await tools.first(id(20));
        \\text(n + await tools.second(n + 1));
    ;
    const typed =
        \\type N = number;
        \\const id = <T>(x: T): T => x;
        \\const n: N = await tools.first(id<N>(20));
        \\text(n! + await tools.second(n + 1) as N);
    ;
    try std.testing.expectEqual(backend.State.waiting, js.start(backend.empty_context, plain));
    const start = ts.startWithLanguage(backend.empty_context, typed, .ts);
    try std.testing.expectEqual(backend.State.waiting, start);
    for (0..3) |i| {
        try std.testing.expectEqualStrings(js.report(), ts.report());
        try std.testing.expectEqual(js.vm.fuel, ts.vm.fuel);
        if (i == 2) break;
        const state: backend.State = if (i == 0) .waiting else .done;
        const id: u32 = @intCast(i + 1);
        const value = if (i == 0) "20" else "22";
        try std.testing.expectEqual(state, try js.resolve(id, value, false));
        try std.testing.expectEqual(state, try ts.resolve(id, value, false));
    }
}

fn compile(cell: *backend.Cell, smith: *std.testing.Smith) anyerror!void { // tidy: vtable
    var source: [4096]u8 = undefined;
    const stop = "throw 0;\n";
    @memcpy(source[0..stop.len], stop);
    const len = smith.slice(source[stop.len..]);
    try cell.recycle();
    const state = cell.startWithLanguage(backend.empty_context, source[0 .. stop.len + len], .ts);
    try std.testing.expectEqual(backend.State.failed, state);
    try std.testing.expect(cell.report().len != 0);
}

test "fuzz: type erasure preserves the first throw or rejects the module" {
    var cell = try backend.Cell.open(.{ .memory_bytes = 4 << 20, .seed = 1 });
    defer cell.close();
    try std.testing.fuzz(&cell, compile, .{ .corpus = &.{
        "const f=<T>(x:T):T=>x; f<Array<A<B>>>([])!",
        "let x: { a: [number, string], b?: A | B }[] = []",
        "const a = q ? (x): T => x : y => y",
        "import type {T} from 'm'; export type U<T> = T & {x:T}",
        "function f<T>(a: T = x<T,U>(1)) { return a as const }",
        "type X = A<B<C<D<E<>>>",
        "interface X<T> { readonly n?: { name: string } }",
    } });
}
