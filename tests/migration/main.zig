//! Native and WASI hosts for a loop and a pending call. The process exits after each command,
//! so a resume can use only the bytes from stdin. The fuel law comes from `specs/js-018-cells` C2.
const std = @import("std");
const backend = @import("backend");
const Cell = backend.Cell;

// Keep the caller's left operand, the loop's locals and a mutable heap object live together.
const source =
    \\const identity = x => x
    \\let last
    \\function fold() {
    \\  let n = 0
    \\  for (let i = 0; i < 4096; i++) {
    \\    const f = () => i & 7
    \\    if (f !== last) n += f()
    \\    last = f
    \\  }
    \\  return n + last()
    \\}
    \\function sum(box) {
    \\  let n = 0
    \\  for (let i = 1; i <= 10000; i++) n += identity(i)
    \\  return n + box.count++
    \\}
    \\function* counter() {
    \\  try { throw yield 37 + sum({count: 0}) }
    \\  catch (n) { return n + 1 }
    \\}
    \\const g = counter()
    \\const value = g.next().value
    \\const total = fold()
    \\function* ledger(n) {
    \\  let balance = 7
    \\  for (let i = 0; i < n; i++) {
    \\    const change = yield { debit: i, unit: 'kg', credit: i * 3 }
    \\    balance -= change
    \\  }
    \\  return balance
    \\}
    \\function reconcile(stream) {
    \\  let change = 0
    \\  while (true) {
    \\    const row = stream.next(change)
    \\    if (row.done) return row.value
    \\    change = row.value.debit - row.value.credit
    \\  }
    \\}
    \\const balance = reconcile(ledger(4096))
    \\const rows = []
    \\for (let i = 0; i < 1024; i++) rows.push({x: i})
    \\let reads = 0
    \\rows[713] = {get x() { reads++; return 12345 }}
    \\rows[897] = {x: 'skip'}
    \\const offset = n => x => {
    \\  if (typeof x !== 'number') return {ok: false}
    \\  return {ok: true, amount: x + n}
    \\}
    \\const adjust = offset(3)
    \\function aggregate() {
    \\  let sum = 0
    \\  for (let i = 0; i < rows.length; i++) {
    \\    const item = adjust(rows[i].x)
    \\    if (item.ok) sum += item.amount
    \\  }
    \\  return sum
    \\}
    \\const adjusted = aggregate()
    \\const input = 'Āa12:b3,'.repeat(160)
    \\const pair = /([ab])(\d+)/g
    \\const before = input.replace(pair, '$2:$1')
    \\const answer = await tools.echo(12)
    \\if (input.replace(pair, '$2:$1') !== before) throw Error('changed captures')
    \\text([value, total, g.next(answer).value, balance, adjusted, reads].join(':'))
;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) return error.InvalidCommand;
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &stdout.interface;
    if (std.mem.eql(u8, args[1], "roots")) {
        try roots(out);
    } else if (std.mem.eql(u8, args[1], "restore-roots")) {
        var stdin = std.Io.File.stdin().readerStreaming(init.io, &.{});
        const bytes = try stdin.interface.allocRemaining(arena, .limited(Cell.max_snapshot_bytes));
        var cell = try Cell.thaw(.{}, bytes);
        defer cell.close();
        try finish(&cell);
        try out.writeAll(cell.report());
    } else if (std.mem.eql(u8, args[1], "resume")) {
        var stdin = std.Io.File.stdin().readerStreaming(init.io, &.{});
        const bytes = try stdin.interface.allocRemaining(arena, .limited(Cell.max_snapshot_bytes));
        try branches(bytes, out);
    } else {
        const capture = std.mem.eql(u8, args[1], "capture");
        const exchange = std.mem.eql(u8, args[1], "exchange");
        const aggregate = std.mem.eql(u8, args[1], "aggregate");
        const pause = aggregate or exchange or capture or std.mem.eql(u8, args[1], "pause");
        const wait = std.mem.eql(u8, args[1], "wait");
        if (!pause and !wait and !std.mem.eql(u8, args[1], "run")) return error.InvalidCommand;
        const slice: u64 = if (aggregate)
            89003
        else if (exchange)
            70001
        else if (capture)
            50003
        else if (pause)
            15006
        else
            0;
        var cell = try Cell.open(.{ .seed = 1, .slice = slice });
        defer cell.close();
        const state = cell.start(backend.empty_context, source);
        if (pause) {
            if (state != .paused or cell.vm.fp < 2) return error.NotInLoop;
            const expected = if (aggregate)
                "aggregate"
            else if (exchange)
                "reconcile"
            else if (capture)
                "fold"
            else
                "sum";
            try checkLoop(&cell, expected);
            try cell.snapshot(out);
        } else {
            if (state != .waiting) return error.UnexpectedStop;
            if (wait) {
                try cell.snapshot(out);
                return out.flush();
            }
            try finish(&cell);
            try result(&cell, out);
        }
    }
    try out.flush();
}

/// Equal buffers compress to a short delta even if both stay live. Distinct multipliers
/// make each array cost about 256 KiB. Only the second crosses the await.
fn roots(out: *std.Io.Writer) !void {
    // An odd limit forces padding before VM state. Neither padding nor release advice
    // may reach a neighboring allocation in the host's pool.
    const limits: backend.Limits = .{ .memory_bytes = (4 << 20) + 17, .seed = 1 };
    const size = try Cell.memoryRequired(limits);
    const gpa = if (@import("builtin").cpu.arch.isWasm())
        std.heap.wasm_allocator
    else
        std.heap.page_allocator;
    const block = try gpa.alignedAlloc(u8, .@"16", size + 32);
    defer gpa.free(block);
    @memset(block, 0xa5);
    const storage = block[16..][0..size];
    if (Cell.initInPlace(limits, storage[0 .. size - 1])) |opened| {
        var short = opened;
        short.close();
        return error.ShortBlockAccepted;
    } else |err| if (err != error.OutOfMemory) return err;
    var cell = try Cell.initInPlace(limits, storage);
    defer cell.close();
    const script =
        \\function build(step) {
        \\  const a = new Uint32Array(65536)
        \\  for (let i = 0; i < a.length; i++) a[i] = Math.imul(i + 1, step)
        \\  return a
        \\}
        \\const dead = build(2246822519)
        \\const live = build(2654435761)
        \\const k = dead[0]
        \\Array.prototype.tag = 73
        \\const answer = await tools.echo(12)
        \\if ([].tag !== 73) throw Error('lost private prototype')
        \\text([k, live[0], live[65535], answer].join(':'))
    ;
    if (cell.start(backend.empty_context, script) != .waiting) return error.UnexpectedStop;
    try cell.snapshot(out);
    try cell.recycle();
    if (cell.start(backend.empty_context, "if ('tag' in []) throw Error()") != .done)
        return error.Leak;
    if (!std.mem.allEqual(u8, block[0..16], 0xa5)) return error.Underflow;
    if (!std.mem.allEqual(u8, block[16 + size ..], 0xa5)) return error.Overflow;
}

fn branches(bytes: []u8, out: *std.Io.Writer) !void {
    var second = try Cell.thaw(.{}, bytes);
    defer second.close();
    {
        var first = try Cell.thaw(.{}, bytes);
        defer first.close();
        // Neither branch may borrow the input or share loop state with the other branch.
        @memset(bytes, 0);
        try finish(&first);
        try result(&first, out);
    }
    try finish(&second);
    try result(&second, out);
}

fn finish(cell: *Cell) !void {
    var resolved = false;
    for (0..128) |_| {
        switch (cell.run.phase) {
            .paused => _ = try cell.proceed(),
            .waiting => {
                if (resolved or !cell.writeWaiting()) return error.ReplayedCall;
                resolved = true;
                _ = try cell.resolve(1, "12", false);
            },
            .done => return if (resolved) {} else error.LostCall,
            else => return error.UnexpectedStop,
        }
    }
    return error.TooManySlices;
}

fn result(cell: *Cell, out: *std.Io.Writer) !void {
    // Add 37 to the sum of 1 through 10000, then 512 runs of 0 through 7 plus the last 7.
    // The ledger adds twice each index, so its balance is 7 + 4095 * 4096.
    // The getter adds 12345 - 713 once. Drop 897 + 3 from 1024 * (1023 / 2 + 3).
    const expected =
        \\{"calls":[],"output":[{"text":"50005037:14343:13:16773127:537580:1","type":"text"}]}
    ;
    if (!std.mem.eql(u8, expected, cell.report())) return error.WrongReport;
    const left = cell.vm.fuel +| cell.vm.fuel_overdraft;
    try out.print("{s} fuel={d}\n", .{ cell.report(), left });
}

fn checkLoop(cell: *Cell, expected: []const u8) !void {
    const heap = &cell.vm.heap;
    for (cell.vm.frames[0..cell.vm.fp]) |frame| {
        if (!heap.strIs(heap.code(frame.code).name, expected)) continue;
        if (std.mem.eql(u8, expected, "sum")) {
            const code = heap.code(frame.code);
            const names = heap.raw(@TypeOf(cell.vm.stack[0]), code.names);
            for (names[0..code.nslots], 0..) |name, index| {
                if (!name.isString() or !heap.strIs(name.payload(), "n")) continue;
                const partial = cell.vm.stack[frame.base + index];
                if (!partial.isNumber()) return error.WrongBinding;
                if (partial.asNumber() != 5000 * 5001 / 2) return error.WrongIteration;
                break;
            } else return error.MissingBinding;
        }
        break;
    } else return error.WrongLoop;
}
