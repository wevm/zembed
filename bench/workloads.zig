//! Original JS workloads inspired by djs tests/bench at 21eda41a, Ibex bench/workloads.mjs
//! at 97a44c3 and QuickJS tests/microbench.js at 1febd3c. Each prints one checked result.
const std = @import("std");

pub const Workload = struct { name: []const u8, source: []const u8, expect: []const u8 };

pub const extra = [_]Workload{
    shape(1),      shape(2),       shape(4),
    .{
        .name = "app-schema",
        .source =
        \\const between = (lo, hi) => x => x >= lo && x < hi
        \\const rules = { age: between(18, 65), name: s => s.length > 1 }
        \\const keys = Object.keys(rules)
        \\let valid = 0
        \\for (let i = 0; i < 50000; i++) {
        \\  const row = { age: i % 100, name: i % 5 ? 'Ada' : '' }
        \\  if (keys.every(k => rules[k](row[k]))) valid++
        \\}
        \\text(valid)
        ,
        .expect = "19000",
    },
    .{
        .name = "app-generator",
        .source =
        \\function* stream() {
        \\  for (let i = 0; i < 50000; i++) yield { debit: i, credit: 3 * i }
        \\}
        \\let balance = 7
        \\for (const row of stream()) balance += row.credit - row.debit
        \\text(balance)
        ,
        .expect = "2499950007",
    },
    .{
        .name = "array-pipeline",
        .source =
        \\const xs = []
        \\for (let i = 0; i < 40000; i++) xs.push(i % 100)
        \\const ys = xs.filter(x => x % 2).map(x => x * 3).sort((a, b) => a - b)
        \\text(ys[10000] + ':' + ys.reduce((sum, x) => sum + x, 0))
        ,
        .expect = "153:3000000",
    },
    .{
        .name = "array-stack",
        .source =
        \\const stack = []
        \\let total = 0
        \\for (let i = 0; i < 100000; i++) {
        \\  stack.push(i, i + 1)
        \\  total += stack.pop() - stack.pop()
        \\}
        \\text(total + ':' + stack.length)
        ,
        .expect = "100000:0",
    },
    .{
        .name = "micro-float",
        .source =
        \\let total = 0
        \\for (let i = 1; i <= 200000; i++) total += Math.sqrt(i * i) / 4
        \\text(total)
        ,
        .expect = "5000025000",
    },
    .{
        .name = "micro-properties",
        .source =
        \\const state = { x: 0, y: 7 }
        \\for (let i = 0; i < 250000; i++) {
        \\  state.x += i & 3
        \\  state.y += state.x
        \\}
        \\text(state.x + ':' + state.y)
        ,
        .expect = "375000:46874875007",
    },
    .{
        .name = "micro-closures",
        .source =
        \\const bind = x => y => x + y
        \\let sum = 0
        \\for (let i = 0; i < 50000; i++) sum += bind(i)(3)
        \\text(sum)
        ,
        .expect = "1250125000",
    },
    .{
        .name = "micro-utf16",
        .source =
        \\const input = 'Ō42:東京,Ā17:京都;'.repeat(5000)
        \\const result = input.replace(/([ĀŌ])(\d+):東京/g, '$2')
        \\text(result.length + ':' + result.slice(-10))
        ,
        .expect = "50000:42,Ā17:京都;",
    },
    .{
        .name = "memory-map-churn",
        .source =
        \\const m = new Map()
        \\let removed = 0
        \\for (let i = 0; i < 100000; i++) {
        \\  m.set(i, { id: i })
        \\  if (m.delete(i - 1000)) removed++
        \\}
        \\text(removed + ':' + m.size + ':' + m.get(99000).id)
        ,
        .expect = "99000:1000:99000",
    },
    objects(1000), objects(10000), objects(100000),
    bytes(1),      bytes(4),       bytes(16),
    .{
        .name = "stream-batches",
        .source = @embedFile("batches.js"),
        // Per batch: sum of 0 through 4999, 38,890 label bytes and 5000 batch ids.
        .expect = "2069422400:156:item4999",
    },
    .{
        .name = "stream-pages",
        .source = @embedFile("pages.js"),
        // Each MiB contributes 256 copies of k+1, plus k from the previous buffer.
        .expect = "2484192",
    },
    .{
        .name = "stream-search",
        .source =
        \\const line = 'info: completed task '.repeat(5000) + 'error: 42'
        \\let sum = 0
        \\for (let i = 0; i < 1000; i++) sum += line.indexOf('error:', i)
        \\text(sum)
        ,
        .expect = "105000000",
    },
};

fn shape(comptime n: u32) Workload {
    const count = std.fmt.comptimePrint("{d}", .{n});
    return .{
        .name = "app-shapes-" ++ count,
        .source = "const count = " ++ count ++ "\n" ++
            \\const rows = [{x: 2, y: 3}, {y: 3, x: 2}, {a: 0, x: 2, y: 3}, {x: 2, a: 0, y: 3}]
            \\function area(row) { return row.x * row.y }
            \\let sum = 0
            \\for (let i = 0; i < 250000; i++) sum += area(rows[i % count])
            \\text(sum)
        ,
        .expect = "1500000",
    };
}

fn objects(comptime n: u32) Workload {
    const count = std.fmt.comptimePrint("{d}", .{n});
    return .{
        .name = "memory-live-" ++ count,
        .source = "const count = " ++ count ++ "\n" ++
            \\const rows = []
            \\for (let i = 0; i < count; i++) rows.push({ id: i, value: 2 * i + 1 })
            \\let sum = 0
            \\for (let i = count - 1; i >= 0; i--) sum += rows[i].value
            \\text(sum)
        ,
        .expect = std.fmt.comptimePrint("{d}", .{@as(u64, n) * n}),
    };
}

fn bytes(comptime mib: u32) Workload {
    const size = std.fmt.comptimePrint("{d}", .{mib});
    return .{
        .name = "memory-u8-" ++ size ++ "MiB",
        .source = "const data = new Uint8Array(" ++ size ++ " << 20)\n" ++
            \\let sum = 0
            \\for (let i = 0; i < data.length; i += 4096) data[i] = 1 + (i >>> 12 & 15)
            \\for (let i = data.length - 4096; i >= 0; i -= 4096) sum += data[i]
            \\text(sum)
        ,
        .expect = std.fmt.comptimePrint("{d}", .{mib * 16 * 136}),
    };
}
