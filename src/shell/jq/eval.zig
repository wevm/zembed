//! Runs a parsed jq program on one input, producing each output in turn, as jq 1.7.1's
//! backtracking machine does (src/execute.c): a generator yields a value to its
//! continuation, and asking for the next value backtracks to the last choice point.
//!
//! Continuations and environments are immutable linked records, so a choice point saves
//! the machine's state in constant space, and the one loop in `run` dispatches every step
//! without native recursion. Each step spends one unit of the shell's fuel. A value in
//! path mode carries its path from the input, for `path(f)` and the assignments.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the jq machine holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const json = @import("json.zig");
const parse = @import("parse.zig");
const natives = @import("natives.zig");
const Value = json.Value;
const Node = parse.Node;
const none = parse.none;

pub const Error = error{ OutOfMemory, Limit, Halt, Compile };

/// The most choice points a machine holds before it stops with `error.Limit`.
pub const max_choices = 1 << 20;

pub const Path = struct { key: Value, prev: ?*const Path, len: u32 };

/// A value and, in path mode, the path that reached it.
pub const Item = struct { v: Value, path: ?*const Path = null };

pub const Env = struct {
    name: Bytes,
    kind: enum { value, closure, func, label },
    value: Value = .null,
    node: u32 = none,
    env: ?*const Env = null,
    arity: u32 = 0,
    label: u32 = 0,
    next: ?*const Env = null,
};

const TryList = struct { id: u32, next: ?*const TryList };

pub const Cell = struct { acc: Value = .null, items: std.ArrayList(
    Value,
) = .empty, found: bool = false };

const KTag = enum(u8) {
    done,
    pipe,
    field,
    index_key,
    index_apply,
    slice_from,
    slice_to,
    slice_apply,
    iterate,
    binop_r,
    binop_l,
    and_l,
    or_l,
    to_bool,
    neg,
    collect,
    object_key,
    object_value,
    interp,
    if_,
    as,
    reduce_init,
    reduce_item,
    reduce_store,
    foreach_init,
    foreach_item,
    foreach_update,
    try_exit,
    alt_filter,
    path_out,
    native_arg,
    path_native,
};

pub const K = struct {
    tag: KTag,
    node: u32 = none,
    env: ?*const Env = null,
    input: Item = .{ .v = .null },
    data: Value = .null,
    extra: Value = .null,
    cell: ?*Cell = null,
    idx: u32 = 0,
    tries: ?*const TryList = null,
    next: ?*const K = null,
};

const CTag = enum(u8) {
    resume_,
    iter,
    reduce_done,
    alt_else,
    try_mark,
    label_mark,
    collect_done,
    range,
};

const Choice = struct {
    tag: CTag,
    node: u32 = none,
    input: Item = .{ .v = .null },
    env: ?*const Env = null,
    k: ?*const K = null,
    cell: ?*Cell = null,
    id: u32 = 0,
    container: Value = .null,
    pos: u32 = 0,
    from: f64 = 0,
    to: f64 = 0,
    by: f64 = 0,
    tries: ?*const TryList = null,
};

/// The host's side: where outputs, messages and further inputs go.
pub const Host = struct {
    context: *anyopaque,
    output: *const fn (*anyopaque, Value) Error!void,
    message: *const fn (*anyopaque, Bytes) void,
    input: *const fn (*anyopaque) ?Value,
    filename: *const fn (*anyopaque) Value,
};

pub const Machine = struct {
    a: Allocator,
    tree: *const parse.Tree,
    host: Host,
    fuel: *u64,
    choices: std.ArrayList(Choice) = .empty,
    tries: ?*const TryList = null,
    next_id: u32 = 1,
    /// The value of the last uncaught error, when an input ended with one.
    failed: ?Value = null,
    halt_status: ?u8 = null,
    globals: ?*const Env = null,
    /// The value of `$ENV` and `env`.
    env: Value = .null,

    fn node(m: *const Machine, i: u32) Node {
        assert(m.choices.items.len <= max_choices);
        assert(i < m.tree.nodes.len);
        return m.tree.nodes[i];
    }

    pub fn kont(m: *Machine, k: K) Error!*const K {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        const p = try m.a.create(K);
        p.* = k;
        assert(p.tag == k.tag);
        return p;
    }

    fn choice(m: *Machine, c: Choice) Error!void {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        var x = c;
        x.tries = m.tries;
        if (m.choices.items.len >= max_choices) return error.Limit;
        try m.choices.append(m.a, x);
        assert(m.choices.items.len > 0);
    }

    pub fn bind(m: *Machine, env: ?*const Env, b: Env) Error!*const Env {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        const p = try m.a.create(Env);
        p.* = b;
        p.next = env;
        assert(p.next == env);
        return p;
    }

    /// The machine's next step.
    pub const Step = union(enum) {
        eval: struct { node: u32, input: Item, env: ?*const Env, k: ?*const K },
        ret: struct { item: Item, k: ?*const K },
        back,
        raise: Value,
    };

    /// Runs the program on one input until every output is produced.
    pub fn run(m: *Machine, root: u32, input: Value, env: ?*const Env) Error!void {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        m.choices.clearRetainingCapacity();
        m.tries = null;
        m.failed = null;
        const done = try m.kont(.{ .tag = .done });
        assert(m.choices.items.len == 0);
        assert(m.tries == null);
        var step: Step = .{
            .eval = .{
                .node = root,
                .input = .{
                    .v = input,
                },
                .env = env,
                .k = done,
            },
        };
        for (0..std.math.maxInt(u32)) |_| {
            if (m.fuel.* == 0) return error.Limit;
            m.fuel.* -= 1;
            step = switch (step) {
                .eval => |e| try m.eval(e.node, e.input, e.env, e.k),
                .ret => |r| try m.ret(r.item, r.k.?),
                .back => (try m.backtrack()) orelse return,
                .raise => |v| (try m.raise(v)) orelse return,
            };
        }
        unreachable;
    }

    fn evalStep(n: u32, input: Item, env: ?*const Env, k: ?*const K) Step {
        return .{ .eval = .{ .node = n, .input = input, .env = env, .k = k } };
    }

    fn retStep(item: Item, k: ?*const K) Step {
        return .{ .ret = .{ .item = item, .k = k } };
    }

    fn plain(input: Item) Item {
        return .{ .v = input.v };
    }

    pub fn fail(m: *Machine, comptime fmt: []const u8, args: anytype) Error!Step {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        return .{ .raise = .{ .string = try m.a.print(fmt, args) } };
    }

    /// Evaluates `child` with a new continuation in front of `k`.
    fn push(m: *Machine, child: u32, input: Item, env: ?*const Env, kk: K) Error!Step {
        assert(child != none);
        assert(kk.tag != .done);
        return evalStep(child, input, env, try m.kont(kk));
    }

    fn eval(m: *Machine, i: u32, input: Item, env: ?*const Env, k: ?*const K) Error!Step {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        const n = m.node(i);
        const in = plain(input);
        assert(in.path == null);
        const full: K = .{ .tag = .done, .node = i, .input = input, .env = env, .next = k };
        switch (n.kind) {
            .identity => return retStep(input, k),
            .literal => return retStep(.{ .v = n.v }, k),
            .field => return m.push(n.a, input, env, .{ .tag = .field, .node = i, .next = k }),
            .index => return m.push(n.b, in, env, with(full, .index_key)),
            .slice => return m.slice(i, input, env, k),
            .iterate => return m.push(n.a, input, env, .{ .tag = .iterate, .next = k }),
            .optional => return m.tryNode(n.a, none, input, env, k),
            .try_ => return m.tryNode(n.a, n.b, input, env, k),
            .pipe => return m.push(n.a, input, env, .{
                .tag = .pipe,
                .node = n.b,
                .env = env,
                .next = k,
            }),
            .comma => {
                try m.choice(.{ .tag = .resume_, .node = n.b, .input = input, .env = env, .k = k });
                return evalStep(n.a, input, env, k);
            },
            .neg => return m.push(n.a, in, env, .{ .tag = .neg, .next = k }),
            .binop => return m.push(n.b, in, env, with(full, .binop_r)),
            .and_, .or_ => {
                var kk = with(full, if (n.kind == .and_) .and_l else .or_l);
                kk.node = n.b;
                return m.push(n.a, in, env, kk);
            },
            .alt => return m.alt(i, input, env, k),
            .array => return m.collect(n.a, input, env, k),
            .object => return m.object(i, 0, &.{}, input, env, k),
            .interp => return m.interp(i, 0, "", input, env, k),
            .format => {
                const v = try natives.format(m, n.s, input.v) orelse
                    return m.fail("{s} is not a valid format", .{n.s});
                return retStep(.{ .v = v }, k);
            },
            .if_ => return m.push(n.a, in, env, with(full, .if_)),
            .as => return m.push(n.a, in, env, with(full, .as)),
            .reduce, .foreach => {
                const tag: KTag = if (n.kind == .reduce) .reduce_init else .foreach_init;
                return m.push(n.b, in, env, with(full, tag));
            },
            .label => {
                const id = m.next_id;
                m.next_id += 1;
                try m.choice(.{ .tag = .label_mark, .id = id });
                const e = try m.bind(env, .{ .name = n.s, .kind = .label, .label = id });
                return evalStep(n.a, input, e, k);
            },
            .break_ => return m.breakTo(n.s, env),
            .variable => return m.variable(n.s, env, k),
            .call => return m.call(i, input, env, k),
            .def => {
                const p = try m.a.create(Env);
                p.* = .{ .name = n.s, .kind = .func, .node = i, .arity = n.n, .next = env };
                p.env = p;
                return evalStep(n.b, input, p, k);
            },
        }
    }

    fn with(kk: K, tag: KTag) K {
        assert(kk.tag == .done);
        assert(tag != .done);
        var x = kk;
        x.tag = tag;
        return x;
    }

    fn variable(m: *Machine, name: Bytes, env: ?*const Env, k: ?*const K) Error!Step {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        var e = env;
        for (0..1 << 20) |_| {
            const b = e orelse break;
            if (b.kind == .value and std.mem.eql(
                u8,
                b.name,
                name,
            )) return retStep(
                .{
                    .v = b.value,
                },
                k,
            );
            e = b.next;
        }
        if (std.mem.eql(u8, name, "ENV")) return retStep(.{ .v = try natives.environment(m) }, k);
        if (std.mem.eql(u8, name, "__prog_args")) return retStep(.{ .v = .{ .array = &.{} } }, k);
        return m.compileError("${s} is not defined", .{name});
    }

    pub fn compileError(m: *Machine, comptime fmt: []const u8, args: anytype) Error {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        const text = try m.a.print(
            "jq: error: " ++ fmt ++ " at <top-level>, line 1:\njq: 1 compile error\n",
            args,
        );
        m.host.message(m.host.context, text);
        return error.Compile;
    }

    fn breakTo(m: *Machine, name: Bytes, env: ?*const Env) Error!Step {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        var e = env;
        const id: u32 = blk: for (0..1 << 20) |_| {
            const b = e orelse return m.compileError("$*label-{s} is not defined", .{name});
            if (b.kind == .label and std.mem.eql(u8, b.name, name)) break :blk b.label;
            e = b.next;
        } else unreachable;
        assert(id > 0);
        while (m.choices.pop()) |c| {
            if (c.tag == .label_mark and c.id == id) return .back;
        }
        return .back;
    }

    fn tryNode(
        m: *Machine,
        body: u32,
        handler: u32,
        input: Item,
        env: ?*const Env,
        k: ?*const K,
    ) Error!Step {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        const id = m.next_id;
        m.next_id += 1;
        assert(m.next_id > id);
        try m.choice(
            .{
                .tag = .try_mark,
                .id = id,
                .node = handler,
                .input = plain(
                    input,
                ),
                .env = env,
                .k = k,
            },
        );
        const outer = m.tries;
        const list = try m.a.create(TryList);
        list.* = .{ .id = id, .next = outer };
        m.tries = list;
        assert(m.tries.?.id == id);
        return evalStep(
            body,
            input,
            env,
            try m.kont(
                .{
                    .tag = .try_exit,
                    .tries = outer,
                    .next = k,
                },
            ),
        );
    }

    fn alt(m: *Machine, i: u32, input: Item, env: ?*const Env, k: ?*const K) Error!Step {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        const n = m.node(i);
        const cell = try m.a.create(Cell);
        cell.* = .{};
        const id = m.next_id;
        m.next_id += 1;
        assert(m.next_id > id);
        try m.choice(
            .{
                .tag = .alt_else,
                .id = id,
                .cell = cell,
                .node = n.b,
                .input = input,
                .env = env,
                .k = k,
            },
        );
        const outer = m.tries;
        const list = try m.a.create(TryList);
        list.* = .{ .id = id, .next = outer };
        m.tries = list;
        assert(m.tries.?.id == id);
        return evalStep(
            n.a,
            input,
            env,
            try m.kont(
                .{
                    .tag = .alt_filter,
                    .cell = cell,
                    .tries = outer,
                    .next = k,
                },
            ),
        );
    }

    fn collect(m: *Machine, body: u32, input: Item, env: ?*const Env, k: ?*const K) Error!Step {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        const cell = try m.a.create(Cell);
        cell.* = .{};
        try m.choice(.{ .tag = .collect_done, .cell = cell, .k = k });
        assert(m.choices.items.len > 0);
        if (body == none) return .back;
        return evalStep(body, plain(input), env, try m.kont(.{ .tag = .collect, .cell = cell }));
    }

    fn slice(m: *Machine, i: u32, input: Item, env: ?*const Env, k: ?*const K) Error!Step {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        const n = m.node(i);
        assert(n.kind == .slice);
        const next = try m.kont(
            .{
                .tag = .slice_from,
                .node = i,
                .input = input,
                .env = env,
                .next = k,
            },
        );
        if (n.b == none) return retStep(.{ .v = .null }, next);
        return evalStep(n.b, plain(input), env, next);
    }

    fn object(
        m: *Machine,
        i: u32,
        entry: u32,
        partial: []const json.Pair,
        input: Item,
        env: ?*const Env,
        k: ?*const K,
    ) Error!Step {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        const n = m.node(i);
        assert(n.kind == .object);
        if (entry >= n.n) return retStep(.{ .v = .{ .object = partial } }, k);
        const key_node = m.tree.lists[n.list + entry * 2];
        return evalStep(key_node, plain(input), env, try m.kont(.{
            .tag = .object_key,
            .node = i,
            .idx = entry,
            .data = .{ .object = partial },
            .input = input,
            .env = env,
            .next = k,
        }));
    }

    fn interp(
        m: *Machine,
        i: u32,
        part: u32,
        text: Bytes,
        input: Item,
        env: ?*const Env,
        k: ?*const K,
    ) Error!Step {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        const n = m.node(i);
        assert(n.kind == .interp);
        var acc = text;
        var p = part;
        // Literal parts sit at even positions.
        while (p < n.n and p % 2 == 0) : (p += 1) {
            const lit = m.node(m.tree.lists[n.list + p]).v.string;
            acc = try std.mem.concat(m.a, u8, &.{ acc, lit });
        }
        if (p >= n.n) return retStep(.{ .v = .{ .string = acc } }, k);
        return evalStep(m.tree.lists[n.list + p], plain(input), env, try m.kont(.{
            .tag = .interp,
            .node = i,
            .idx = p,
            .data = .{ .string = acc },
            .input = input,
            .env = env,
            .next = k,
        }));
    }

    fn backtrack(m: *Machine) Error!?Step {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        while (m.choices.pop()) |c| {
            m.tries = c.tries;
            switch (c.tag) {
                .resume_ => return evalStep(c.node, c.input, c.env, c.k),
                .iter => {
                    const v = c.container;
                    const len: u32 = @intCast(if (v == .array) v.array.len else v.object.len);
                    assert(c.pos < len);
                    if (c.pos + 1 < len) {
                        var again = c;
                        again.pos += 1;
                        try m.choices.append(m.a, again);
                    }
                    return retStep(try m.member(c.input, v, c.pos), c.k);
                },
                .range => {
                    const up = c.by > 0;
                    if ((up and c.from >= c.to) or (!up and c.from <= c.to) or c.by == 0) continue;
                    var again = c;
                    again.from += c.by;
                    try m.choices.append(m.a, again);
                    return retStep(.{ .v = Value.num(c.from) }, c.k);
                },
                .reduce_done => return retStep(.{ .v = c.cell.?.acc }, c.k),
                .collect_done => return retStep(.{ .v = .{ .array = c.cell.?.items.items } }, c.k),
                .alt_else => {
                    if (c.cell.?.found) continue;
                    return evalStep(c.node, c.input, c.env, c.k);
                },
                .try_mark, .label_mark => continue,
            }
        }
        return null;
    }

    /// The element at position `pos` of an iterated container, with its path.
    fn member(m: *Machine, from: Item, v: Value, pos: u32) Error!Item {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        if (v == .array) return .{
            .v = v.array[pos],
            .path = try m.extend(
                from.path,
                Value.num(
                    @floatFromInt(
                        pos,
                    ),
                ),
            ),
        };
        const p = v.object[pos];
        assert(v == .object);
        return .{ .v = p.value, .path = try m.extend(from.path, .{ .string = p.key }) };
    }

    pub fn extend(m: *Machine, path: ?*const Path, key: Value) Error!?*const Path {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        const p = path orelse return null;
        const q = try m.a.create(Path);
        q.* = .{ .key = key, .prev = p, .len = p.len + 1 };
        assert(q.len > p.len);
        return q;
    }

    pub fn pathArray(m: *Machine, path: *const Path) Error!Value {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        const out = try m.a.alloc(Value, path.len);
        assert(out.len == path.len);
        var p: ?*const Path = path;
        var k = path.len;
        while (k > 0) {
            k -= 1;
            out[k] = p.?.key;
            p = p.?.prev;
        }
        return .{ .array = out };
    }

    fn raise(m: *Machine, err: Value) Error!?Step {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        const target = if (m.tries) |t| t.id else {
            m.failed = err;
            m.choices.clearRetainingCapacity();
            return null;
        };
        while (m.choices.pop()) |c| {
            if (c.tag == .alt_else and c.id == target) {
                m.tries = c.tries;
                return evalStep(c.node, c.input, c.env, c.k);
            }
            if (c.tag != .try_mark or c.id != target) continue;
            assert(c.id == target);
            m.tries = c.tries;
            if (c.node == none) return .back;
            if (err == .object and err.object.len == 1 and std.mem.eql(
                u8,
                err.object[0].key,
                "__jq",
            )) {
                return .back;
            }
            return evalStep(c.node, .{ .v = err }, c.env, c.k);
        }
        m.failed = err;
        return null;
    }

    fn ret(m: *Machine, item: Item, k: *const K) Error!Step {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        switch (k.tag) {
            .done => {
                try m.host.output(m.host.context, item.v);
                return .back;
            },
            .pipe => return evalStep(k.node, item, k.env, k.next),
            .try_exit => {
                m.tries = k.tries;
                return retStep(item, k.next);
            },
            .alt_filter => {
                m.tries = k.tries;
                if (!item.v.truthy()) return .back;
                k.cell.?.found = true;
                return retStep(item, k.next);
            },
            .collect => {
                try k.cell.?.items.append(m.a, item.v);
                return .back;
            },
            .to_bool => return retStep(.{ .v = Value.boolean(item.v.truthy()) }, k.next),
            .neg => {
                if (item.v != .number) return m.fail("{s} ({s}) cannot be negated", .{
                    json.typeName(item.v),
                    try natives.brief(m.a, item.v),
                });
                return retStep(.{ .v = Value.num(-item.v.number.f) }, k.next);
            },
            .and_l, .or_l => {
                const t = item.v.truthy();
                if (k.tag == .and_l and !t) return retStep(.{ .v = .false }, k.next);
                if (k.tag == .or_l and t) return retStep(.{ .v = .true }, k.next);
                return evalStep(
                    k.node,
                    plain(
                        k.input,
                    ),
                    k.env,
                    try m.kont(
                        .{
                            .tag = .to_bool,
                            .next = k.next,
                        },
                    ),
                );
            },
            .if_ => {
                const n = m.node(k.node);
                const branch = if (item.v.truthy()) n.b else n.c;
                if (branch == none) return retStep(k.input, k.next);
                assert(branch != none);
                return evalStep(branch, k.input, k.env, k.next);
            },
            else => return m.ret2(item, k),
        }
    }

    fn ret2(m: *Machine, item: Item, k: *const K) Error!Step {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        switch (k.tag) {
            .field => {
                const name = m.node(k.node).s;
                return m.index(item, .{ .string = name }, k.next);
            },
            .index_key => {
                const n = m.node(k.node);
                return evalStep(
                    n.a,
                    k.input,
                    k.env,
                    try m.kont(
                        .{
                            .tag = .index_apply,
                            .data = item.v,
                            .next = k.next,
                        },
                    ),
                );
            },
            .index_apply => return m.index(item, k.data, k.next),
            .iterate => {
                const v = item.v;
                const len = switch (v) {
                    .array => |x| x.len,
                    .object => |x| x.len,
                    else => return m.fail("Cannot iterate over {s}{s}", .{
                        json.typeName(v),
                        try natives.paren(m.a, v),
                    }),
                };
                if (len == 0) return .back;
                assert(len != 0);
                if (len > 1) try m.choice(
                    .{
                        .tag = .iter,
                        .container = v,
                        .pos = 1,
                        .input = item,
                        .k = k.next,
                    },
                );
                return retStep(try m.member(item, v, 0), k.next);
            },
            .binop_r => {
                const n = m.node(k.node);
                return evalStep(n.a, plain(k.input), k.env, try m.kont(.{
                    .tag = .binop_l,
                    .node = k.node,
                    .data = item.v,
                    .next = k.next,
                }));
            },
            .binop_l => {
                const op = m.node(k.node).op;
                const r = try natives.binop(m, op, item.v, k.data);
                return switch (r) {
                    .ok => |v| retStep(.{ .v = v }, k.next),
                    .err => |e| .{ .raise = e },
                };
            },
            else => return m.ret3(item, k),
        }
    }

    fn ret3(m: *Machine, item: Item, k: *const K) Error!Step {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        switch (k.tag) {
            .slice_from => {
                const n = m.node(k.node);
                var kk = k.*;
                kk.tag = .slice_to;
                kk.data = item.v;
                kk.tries = null;
                const next = try m.kont(kk);
                if (n.c == none) return retStep(.{ .v = .null }, next);
                return evalStep(n.c, plain(k.input), k.env, next);
            },
            .slice_to => {
                const n = m.node(k.node);
                return evalStep(n.a, k.input, k.env, try m.kont(.{
                    .tag = .slice_apply,
                    .data = k.data,
                    .extra = item.v,
                    .next = k.next,
                }));
            },
            .slice_apply => {
                const pairs = try m.a.alloc(json.Pair, 2);
                assert(pairs.len == 2);
                pairs[0] = .{ .key = "start", .value = k.data };
                pairs[1] = .{ .key = "end", .value = k.extra };
                return m.index(item, .{ .object = pairs }, k.next);
            },
            .object_key => {
                const key = switch (item.v) {
                    .string => item.v,
                    else => return m.fail("Object keys must be strings", .{}),
                };
                const n = m.node(k.node);
                const value_node = m.tree.lists[n.list + k.idx * 2 + 1];
                var kk = k.*;
                kk.tag = .object_value;
                kk.extra = key;
                kk.tries = null;
                return evalStep(value_node, plain(k.input), k.env, try m.kont(kk));
            },
            .object_value => {
                const partial = try natives.withKey(m.a, k.data.object, k.extra.string, item.v);
                return m.object(k.node, k.idx + 1, partial, k.input, k.env, k.next);
            },
            .interp => {
                const fmt = m.node(k.node).s;
                const piece = if (fmt.len == 0) try natives.tostring(m.a, item.v) else blk: {
                    const v = try natives.format(m, fmt, item.v) orelse
                        return m.fail("{s} is not a valid format", .{fmt});
                    break :blk v.string;
                };
                const acc = try std.mem.concat(m.a, u8, &.{ k.data.string, piece });
                return m.interp(k.node, k.idx + 1, acc, k.input, k.env, k.next);
            },
            else => return m.ret4(item, k),
        }
    }

    fn ret4(m: *Machine, item: Item, k: *const K) Error!Step {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        const n = if (k.node != none) m.node(k.node) else Node{ .kind = .identity };
        switch (k.tag) {
            .as => {
                const env = try natives.destructure(m, k.env, n.c, item.v) orelse
                    return m.fail("Cannot index {s} with a pattern", .{json.typeName(item.v)});
                return evalStep(n.b, k.input, env, k.next);
            },
            .reduce_init => {
                const cell = try m.a.create(Cell);
                cell.* = .{ .acc = item.v };
                try m.choice(.{ .tag = .reduce_done, .cell = cell, .k = k.next });
                return evalStep(n.a, plain(k.input), k.env, try m.kont(.{
                    .tag = .reduce_item,
                    .node = k.node,
                    .cell = cell,
                    .env = k.env,
                }));
            },
            .reduce_item => {
                const env = try natives.destructure(m, k.env, n.d, item.v) orelse
                    return m.fail("Cannot destructure", .{});
                const acc = k.cell.?.acc;
                k.cell.?.acc = .null;
                const kk = try m.kont(.{ .tag = .reduce_store, .cell = k.cell });
                return evalStep(n.c, .{ .v = acc }, env, kk);
            },
            .reduce_store => {
                k.cell.?.acc = item.v;
                return .back;
            },
            .foreach_init => {
                const cell = try m.a.create(Cell);
                cell.* = .{ .acc = item.v };
                return evalStep(n.a, plain(k.input), k.env, try m.kont(.{
                    .tag = .foreach_item,
                    .node = k.node,
                    .cell = cell,
                    .env = k.env,
                    .next = k.next,
                }));
            },
            .foreach_item => {
                const env = try natives.destructure(m, k.env, n.d, item.v) orelse
                    return m.fail("Cannot destructure", .{});
                return evalStep(n.c, .{ .v = k.cell.?.acc }, env, try m.kont(.{
                    .tag = .foreach_update,
                    .node = k.node,
                    .cell = k.cell,
                    .env = env,
                    .next = k.next,
                }));
            },
            .foreach_update => {
                k.cell.?.acc = item.v;
                if (n.e == none) return retStep(.{ .v = item.v }, k.next);
                return evalStep(n.e, .{ .v = item.v }, k.env, k.next);
            },
            .path_out => return m.pathOut(item, k),
            .native_arg => return m.nativeArg(item, k),
            .path_native => return natives.pathNative(m, k.data.string, k.input, item.v, k.next),
            else => unreachable,
        }
    }

    /// Returns the path that reached `item`, as `path(f)` reports it.
    fn pathOut(m: *Machine, item: Item, k: *const K) Error!Step {
        assert(k.tag == .path_out);
        assert(m.choices.items.len <= max_choices);
        const brief = try natives.brief(m.a, item.v);
        const why = "Invalid path expression with result {s}";
        const p = item.path orelse return m.fail(why, .{brief});
        return retStep(.{ .v = try m.pathArray(p) }, k.next);
    }

    /// Indexes a value, extending its path.
    fn index(m: *Machine, target: Item, key: Value, k: ?*const K) Error!Step {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        const r = try natives.index(m.a, target.v, key);
        return switch (r) {
            .ok => |v| retStep(.{ .v = v, .path = try m.extend(target.path, key) }, k),
            .err => |e| .{ .raise = e },
        };
    }

    /// Finds a function or parameter by name and arity.
    fn lookup(env: ?*const Env, name: Bytes, arity: u32) ?*const Env {
        assert(name.len <= max_len);
        var e = env;
        for (0..1 << 24) |_| {
            const b = e orelse return null;
            const callable = b.kind == .func or b.kind == .closure;
            if (callable and b.arity == arity and std.mem.eql(u8, b.name, name)) return b;
            e = b.next;
        }
        return null;
    }

    fn call(m: *Machine, i: u32, input: Item, env: ?*const Env, k: ?*const K) Error!Step {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        const n = m.node(i);
        assert(n.kind == .call);
        if (lookup(env, n.s, n.n)) |b| {
            if (b.kind == .closure) return evalStep(b.node, input, b.env, k);
            const def = m.node(b.node);
            var e: ?*const Env = b.env;
            for (0..def.n) |p| {
                const name = m.tree.params[def.list + p];
                e = try m.bind(e, .{
                    .name = name,
                    .kind = .closure,
                    .node = m.tree.lists[n.list + p],
                    .env = env,
                });
            }
            return evalStep(def.a, input, e, k);
        }
        return m.native(i, input, env, k);
    }

    fn native(m: *Machine, i: u32, input: Item, env: ?*const Env, k: ?*const K) Error!Step {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        const n = m.node(i);
        assert(n.kind == .call);
        const eql = std.mem.eql;
        if (n.n == 0 and eql(u8, n.s, "empty")) return .back;
        if (n.n == 1 and eql(u8, n.s, "path")) {
            const root = try m.a.create(Path);
            root.* = .{ .key = .null, .prev = null, .len = 0 };
            const arg = m.tree.lists[n.list];
            return evalStep(
                arg,
                .{
                    .v = input.v,
                    .path = root,
                },
                env,
                try m.kont(
                    .{
                        .tag = .path_out,
                        .next = k,
                    },
                ),
            );
        }
        if (n.n == 0) return natives.call0(m, n.s, input, k);
        if (!natives.known(
            n.s,
            n.n,
        )) return m.compileError(
            "{s}/{d} is not defined",
            .{
                n.s,
                n.n,
            },
        );
        const arg = m.tree.lists[n.list + n.n - 1];
        return evalStep(arg, plain(input), env, try m.kont(.{
            .tag = .native_arg,
            .node = i,
            .idx = n.n - 1,
            .data = .{ .array = &.{} },
            .input = input,
            .env = env,
            .next = k,
        }));
    }

    /// Gathers a native's arguments, the last one outermost, as jq's cartesian product.
    fn nativeArg(m: *Machine, item: Item, k: *const K) Error!Step {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        const n = m.node(k.node);
        const got = k.data.array;
        const args = try m.a.alloc(Value, got.len + 1);
        assert(args.len > got.len);
        args[0] = item.v;
        @memcpy(args[1..], got);
        if (k.idx == 0) return natives.callN(m, n.s, k.input, args, k.next);
        const arg = m.tree.lists[n.list + k.idx - 1];
        return evalStep(arg, plain(k.input), k.env, try m.kont(.{
            .tag = .native_arg,
            .node = k.node,
            .idx = k.idx - 1,
            .data = .{ .array = args },
            .input = k.input,
            .env = k.env,
            .next = k.next,
        }));
    }

    /// Pushes a choice that yields `from`, `from + by`, ... before `to`.
    pub fn range(m: *Machine, from: f64, to: f64, by: f64, k: ?*const K) Error!Step {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        try m.choice(.{ .tag = .range, .from = from, .to = to, .by = by, .k = k });
        return .back;
    }

    pub fn yield(item: Item, k: ?*const K) Step {
        return retStep(item, k);
    }

    pub fn back() Step {
        return .back;
    }

    pub fn raiseStep(v: Value) Step {
        return .{ .raise = v };
    }

    /// Pushes a choice that yields each element of a container in turn.
    pub fn each(m: *Machine, container: Value, k: ?*const K) Error!Step {
        assert(m.choices.items.len <= max_choices);
        assert(m.next_id > 0);
        const len = if (container == .array) container.array.len else container.object.len;
        if (len == 0) return .back;
        assert(len != 0);
        try m.choice(
            .{
                .tag = .iter,
                .container = container,
                .pos = 0,
                .input = .{
                    .v = container,
                },
                .k = k,
            },
        );
        return .back;
    }
};
